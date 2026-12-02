#!/usr/bin/env bash

# replicate-helm.sh
# Replicate Helm charts from external HTTPS/OCI repositories to the target OCI registry.

set -euo pipefail

CONFIG_FILE="config.yaml"
CHARTS_FILE="charts.yaml"
LOG_FILE="helm_replicator.log"
IMAGE_DIR="${CI_PROJECT_DIR:-$(pwd)}/images"

usage() {
    echo "Usage: $0 [-c <config.yaml>] [-f <charts.yaml>] [-i <images_dir>]"
    echo ""
    echo "Example:"
    echo "  $0 -c config.yaml -f charts.yaml -i images"
    exit 1
}

while getopts "c:f:i:h" opt; do
    case ${opt} in
        c ) CONFIG_FILE=$OPTARG ;;
        f ) CHARTS_FILE=$OPTARG ;;
        i ) IMAGE_DIR=$OPTARG ;;
        h ) usage ;;
        * ) usage ;;
    esac
done
shift $((OPTIND -1))

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Configuration file '$CONFIG_FILE' not found."
    exit 1
fi

if [[ ! -f "$CHARTS_FILE" ]]; then
    echo "ERROR: Charts configuration file '$CHARTS_FILE' not found."
    exit 1
fi

# Ensure helm is installed
if ! command -v helm &> /dev/null; then
    echo "ERROR: 'helm' is required but not installed."
    exit 1
fi

CONFIG_FILE="$(cd "$(dirname "$CONFIG_FILE")" && pwd)/$(basename "$CONFIG_FILE")"
CHARTS_FILE="$(cd "$(dirname "$CHARTS_FILE")" && pwd)/$(basename "$CHARTS_FILE")"
LOG_FILE="$(cd "$(dirname "$LOG_FILE")" && pwd)/$(basename "$LOG_FILE")"

> "$LOG_FILE"

log() {
    local msg="$1"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] $msg" | tee -a "$LOG_FILE"
}

log "Starting Helm replication process."

# Create isolated helm directories so we don't pollute the host or fail on permissions
export HELM_CACHE_HOME=$(mktemp -d)
export HELM_CONFIG_HOME=$(mktemp -d)
export HELM_DATA_HOME=$(mktemp -d)
export REGCTL_CONF_DIR=$(mktemp -d)
CHART_DOWNLOAD_DIR=$(mktemp -d)
mkdir -p "$IMAGE_DIR"
IMAGE_DIR="$(cd "$IMAGE_DIR" && pwd)"
log "Saving extracted image lists to: $IMAGE_DIR"
trap 'rm -rf "$HELM_CACHE_HOME" "$HELM_CONFIG_HOME" "$HELM_DATA_HOME" "$REGCTL_CONF_DIR" "$CHART_DOWNLOAD_DIR"' EXIT

# Parse config.yaml for target_registry and credentials
AWK_SCRIPT='
/^target_registry:/ {
    val = $0; sub(/^target_registry:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "TARGET_REGISTRY=\"" val "\""
}
/^prime:/ {
    val = $0; sub(/^prime:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "PRIME=\"" val "\""
}
/^credentials:[ \t]*$/ { in_creds=1; next }
/^[a-zA-Z_-]+:/ && !/^credentials:/ { in_creds=0 }
in_creds && /^[ \t]+-[ \t]+registry:/ {
    val = $0; sub(/^[ \t]+-[ \t]+registry:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    reg = val
}
in_creds && /^[ \t]+username:/ {
    val = $0; sub(/^[ \t]+username:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    user = val
}
in_creds && /^[ \t]+password:/ {
    val = $0; sub(/^[ \t]+password:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    pass = val
    if (reg != "") {
        # Log into the registry using Helm and regctl
        print "set -o pipefail; helm registry login \"" reg "\" -u \"" user "\" -p \"" pass "\" 2>&1 | tee -a \"$LOG_FILE\" || echo \"Failed to login to " reg "\" | tee -a \"$LOG_FILE\""
        print "HOME=\"$REGCTL_CONF_DIR\" regctl registry login \"" reg "\" -u \"" user "\" -p \"" pass "\" 2>&1 | tee -a \"$LOG_FILE\" || echo \"Failed to login to " reg "\" | tee -a \"$LOG_FILE\""
    }
}
'

EVAL_CMD=$(awk "$AWK_SCRIPT" "$CONFIG_FILE")
eval "$EVAL_CMD"

if [[ -z "${TARGET_REGISTRY:-}" ]]; then
    log "ERROR: target_registry not defined in $CONFIG_FILE"
    exit 1
fi
TARGET_REGISTRY="${TARGET_REGISTRY%/}"

# Parse charts.yaml
AWK_CHARTS='
/^charts:[ \t]*$/ { in_charts=1; next }
/^[a-zA-Z_-]+:/ && !/^charts:/ { in_charts=0 }
in_charts && /^[ \t]+-[ \t]+name:/ {
    if (name != "") {
        print name "|" repo "|" version
    }
    val=$0; sub(/^[ \t]+-[ \t]+name:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    name=val
    repo=""
    version=""
}
in_charts && /^[ \t]+repo:/ {
    val=$0; sub(/^[ \t]+repo:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    repo=val
}
in_charts && /^[ \t]+version:/ {
    val=$0; sub(/^[ \t]+version:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    version=val
}
END {
    if (name != "") {
        print name "|" repo "|" version
    }
}
'

cd "$CHART_DOWNLOAD_DIR"

mapfile -t CHARTS_LIST < <(awk "$AWK_CHARTS" "$CHARTS_FILE")

declare -A TARGET_EXISTING=()
log "Fetching existing Helm chart tags from target registry for pre-comparison..."
declare -A UNIQUE_NAMES=()
for chart_line in "${CHARTS_LIST[@]}"; do
    name=$(echo "$chart_line" | awk -F'|' '{print $1}')
    if [[ -n "$name" ]]; then
        UNIQUE_NAMES["$name"]=1
    fi
done

for name in "${!UNIQUE_NAMES[@]}"; do
    tags=$(HOME="$REGCTL_CONF_DIR" regctl tag ls "${TARGET_REGISTRY}/helm/${name}" 2>/dev/null || true)
    for t in $tags; do
        TARGET_EXISTING["${name}:${t}"]=1
    done
done

TOTAL_CHARTS=0
SUCCESS_COUNT=0
FAILED_COUNT=0
SKIPPED_COUNT=0

declare -a REPLICATED_CHARTS=()
declare -a SKIPPED_CHARTS=()
declare -a FAILED_CHARTS=()

for chart_line in "${CHARTS_LIST[@]}"; do
    name=$(echo "$chart_line" | awk -F'|' '{print $1}')
    repo=$(echo "$chart_line" | awk -F'|' '{print $2}')
    version=$(echo "$chart_line" | awk -F'|' '{print $3}')

    if [[ -z "$name" || -z "$repo" ]]; then continue; fi
    TOTAL_CHARTS=$((TOTAL_CHARTS + 1))
    
    display_version="${version:-latest}"
    if [[ "$version" == "latest" ]]; then
        version="" # clear it so helm treats it as absent
    fi

    # Pre-check if explicit version is already on target registry
    PULL_FROM_TARGET=0
    version_tag="${version//+/_}"
    if [[ -n "$version" && ( -n "${TARGET_EXISTING["${name}:${version}"]:-}" || -n "${TARGET_EXISTING["${name}:${version_tag}"]:-}" ) ]]; then
        # Ensure we also have the images text file generated for the replicator
        if [[ -f "${IMAGE_DIR}/${name}-${version}-images.txt" ]]; then
            log "SKIP: Chart $name:$version already exists on target registry and images file present (pre-check)."
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            SKIPPED_CHARTS+=("$name:$version")
            continue
        else
            log "INFO: Chart $name:$version exists on target, but ${IMAGE_DIR}/${name}-${version}-images.txt is missing. Pulling directly from target registry."
            PULL_FROM_TARGET=1
        fi
    fi
    
    VERSION_ARGS=()
    if [[ -n "$version" ]]; then
        VERSION_ARGS=("--version" "$version")
    fi

    # Find resulting archive file instead of relying on $version string
    # We will just wildcard search for the downloaded file later since helm pull fetches it into the current directory
    CHART_ARCHIVE=""

    if [[ $PULL_FROM_TARGET -eq 1 ]]; then
        # Pull from target registry using OCI-safe tag
        TARGET_TAG="${version_tag:-$version}"
        log "Pulling chart from target: oci://${TARGET_REGISTRY}/helm/$name:$TARGET_TAG"
        if helm pull "oci://${TARGET_REGISTRY}/helm/$name" --version "$TARGET_TAG" 2>&1 | tee -a "$LOG_FILE"; then
            log "SUCCESS: Pulled chart $name:$TARGET_TAG from target registry"
        else
            log "WARN: Failed to pull from target registry, falling back to source repo: $repo"
            PULL_FROM_TARGET=0
        fi
    fi

    if [[ $PULL_FROM_TARGET -eq 0 ]]; then
        log "Replicating Chart: $name ($display_version) from $repo"
        if [[ "$repo" == oci://* ]]; then
        if helm pull "$repo/$name" "${VERSION_ARGS[@]}" 2>&1 | tee -a "$LOG_FILE"; then
            log "SUCCESS: Pulled OCI chart $name:$display_version"
        else
            log "ERROR: Failed to pull OCI chart $name:$display_version"
            FAILED_COUNT=$((FAILED_COUNT + 1))
            FAILED_CHARTS+=("$name:$display_version (pull failed)")
            continue
        fi
    else
        # HTTPS Repo
        if helm repo add "$name" "$repo" --force-update 2>&1 | tee -a "$LOG_FILE"; then
            if helm pull "$name/$name" "${VERSION_ARGS[@]}" 2>&1 | tee -a "$LOG_FILE"; then
                log "SUCCESS: Pulled HTTPS chart $name:$display_version"
            else
                log "ERROR: Failed to pull HTTPS chart $name:$display_version"
                FAILED_COUNT=$((FAILED_COUNT + 1))
                FAILED_CHARTS+=("$name:$display_version (pull failed)")
                continue
            fi
        else
            log "ERROR: Failed to add Helm repo $repo"
            FAILED_COUNT=$((FAILED_COUNT + 1))
            FAILED_CHARTS+=("$name:$display_version (repo add failed)")
            continue
        fi
    fi
    fi

    # Push the downloaded archive to the target registry
    # Format: oci://<target-registry>/helm
    TARGET_OCI="oci://${TARGET_REGISTRY}/helm"
    
    # Locate the downloaded chart archive
    CHART_ARCHIVE=$(ls ${name}-*.tgz 2>/dev/null | head -n 1 || true)
    
    if [[ -n "$CHART_ARCHIVE" && -f "$CHART_ARCHIVE" ]]; then
        # Extract exact version from Chart.yaml inside the tarball
        ACTUAL_VERSION=$(tar -xzOf "$CHART_ARCHIVE" "${name}/Chart.yaml" 2>/dev/null | grep '^version:' | awk '{print $2}' | tr -d '"' | tr -d "'" || true)
        
        if [[ -z "$ACTUAL_VERSION" ]]; then
            # fallback to parsing filename if tar fails
            ACTUAL_VERSION=$(basename "$CHART_ARCHIVE" .tgz | sed "s/^${name}-//")
        fi

        # --- IMAGE EXTRACTION LOGIC ---
        IMAGE_TXT_FILE="${IMAGE_DIR}/${name}-${ACTUAL_VERSION}-images.txt"
        
        log "Extracting images from $name to ${name}-${ACTUAL_VERSION}-images.txt"
        
        if [[ "$repo" == *dp.apps.rancher.io* ]]; then
            tar -xzOf "$CHART_ARCHIVE" "${name}/images-lock.yaml" 2>/dev/null > tmp_lock.yaml || true
            if [ -s tmp_lock.yaml ]; then
                 grep -oE 'image:[[:space:]]*"?([^"]+)"?' tmp_lock.yaml | awk '{print $2}' | tr -d '"'"'" > "$IMAGE_TXT_FILE"
            else
                 log "WARN: images-lock.yaml not found or empty for $name"
                 touch "$IMAGE_TXT_FILE"
            fi
            rm -f tmp_lock.yaml
        elif [[ "$name" == "suse-observability" ]]; then
            log "Using specialized o11y-get-images.sh for $name"
            curl -sLO https://raw.githubusercontent.com/StackVista/helm-charts/master/stable/suse-observability/installation/o11y-get-images.sh
            chmod +x o11y-get-images.sh
            ./o11y-get-images.sh -f "$CHART_ARCHIVE" > "$IMAGE_TXT_FILE" || true
            rm -f o11y-get-images.sh
        elif [[ "$name" == "suse-observability-agent" ]]; then
            log "Using specialized o11y-agent-get-images.sh for $name"
            curl -sLO https://raw.githubusercontent.com/StackVista/helm-charts/master/stable/suse-observability-agent/installation/o11y-agent-get-images.sh
            chmod +x o11y-agent-get-images.sh
            ./o11y-agent-get-images.sh -f "$CHART_ARCHIVE" > "$IMAGE_TXT_FILE" || true
            rm -f o11y-agent-get-images.sh
        else
            tmp_extract=$(mktemp -d)
            tar -xzf "$CHART_ARCHIVE" -C "$tmp_extract"
            
            # Use helm template to render the chart and extract images from the actual kubernetes manifests
            if helm template "$name" "$CHART_ARCHIVE" > "$tmp_extract/rendered.yaml" 2>/dev/null; then
                # Grab explicitly marked image: fields
                awk '/^[[:space:]]*image:[[:space:]]*/ {
                    val = $0; sub(/^[[:space:]]*image:[[:space:]]*"?/, "", val); sub(/"?[[:space:]]*$/, "", val); gsub(/\x27/, "", val);
                    if (val != "") print val
                }' "$tmp_extract/rendered.yaml" >> "$IMAGE_TXT_FILE" || true
                
                # Grab any full image strings from the rendered output (catches env vars, CRD values, etc)
                sed -E 's|https?://[^ "'\''`]+||g' "$tmp_extract/rendered.yaml" | \
                    grep -hoE '([a-zA-Z0-9.-]+(:[0-9]+)?/)?([a-zA-Z0-9._-]+/)+[a-zA-Z0-9._-]+:[a-zA-Z0-9._-]+' >> "$IMAGE_TXT_FILE" || true
            fi
            rm -rf "$tmp_extract"
        fi
        
        # Normalize and filter extracted images
        if [ -s "$IMAGE_TXT_FILE" ]; then
            awk -v prime="${PRIME:-false}" '{
                img = $0
                gsub(/^[ \t]+|[ \t]+$/, "", img)
                gsub(/^["'\''`]+|["'\''`]+$/, "", img)
                
                if (img == "" || img ~ / / || img ~ /{{/ || img ~ /\$/) next
                
                # Clean up leading, trailing, and duplicate slashes
                sub(/^\/+/, "", img)
                sub(/\/+$/, "", img)
                gsub(/\/+/, "/", img)
                if (img == "") next

                # Filter out obvious non-images
                if (img !~ /\// && img !~ /:/) next
                if (img ~ /https?:/ || img ~ /:\/\//) next # URLs or embedded protocol prefixes (e.g. http:svc)
                if (img ~ /^kubernetes\.io\//) next # k8s labels (e.g. kubernetes.io/os:linux)
                if (img ~ /^app\.kubernetes\.io\//) next # k8s app labels
                if (img ~ /^helm\.sh\//) next # helm tracking labels
                if (img ~ /^127\.0\.0\.1/ || img ~ /^localhost(:[0-9]+)?(\/|$)/) next
                if (img ~ /\.svc(\.cluster\.local)?(:[0-9]+)?(\/|$)/) next # k8s service endpoints
                if (img ~ /\.cluster\.local(:[0-9]+)?(\/|$)/) next
                if (img ~ /my\.registry\.local/) next
                if (img ~ /^test\// && img ~ /operator|kubectl/) next # dummy test images from comments/tests
                if (img ~ /-[a-zA-Z0-9]+:[0-9]{2,5}(\/|$)/) next # Matches internal k8s service endpoints (e.g. longhorn-backend:9500)
                if (img ~ /\/api\// || img ~ /\/reload$/) next # HTTP API endpoints
                if (img ~ /:[0-9]{2,5}$/ && img !~ /\//) next # Pure host:port without image
                
                # Add docker.io if no registry hostname is present
                if (img !~ /\//) {
                    img = "docker.io/library/" img
                } else {
                    split(img, p, "/")
                    if (p[1] !~ /\./ && p[1] !~ /localhost/ && p[1] !~ /:/) {
                        img = "docker.io/" img
                    }
                }
                
                # Apply Rancher Prime substitutions
                if (prime == "true" && img ~ /^docker\.io\/rancher\//) {
                    sub(/^docker\.io\/rancher\//, "registry.rancher.com/rancher/", img)
                }

                print img
            }' "$IMAGE_TXT_FILE" | sort -u > "${IMAGE_TXT_FILE}.tmp"
            mv "${IMAGE_TXT_FILE}.tmp" "$IMAGE_TXT_FILE"
        fi
        
        if [ ! -s "$IMAGE_TXT_FILE" ]; then
             log "WARN: No images found or extracted for $name"
             rm -f "$IMAGE_TXT_FILE"
        fi
        # --- END IMAGE EXTRACTION LOGIC ---

        # Check if chart version already exists on target using our cache
        actual_version_tag="${ACTUAL_VERSION//+/_}"
        if [[ -n "${TARGET_EXISTING["${name}:${ACTUAL_VERSION}"]:-}" || -n "${TARGET_EXISTING["${name}:${actual_version_tag}"]:-}" ]]; then
            log "SKIP: Chart $name:$ACTUAL_VERSION already exists on target registry."
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            SKIPPED_CHARTS+=("$name:$ACTUAL_VERSION")
        else
            if helm push "$CHART_ARCHIVE" "$TARGET_OCI" 2>&1 | tee -a "$LOG_FILE"; then
                log "SUCCESS: Pushed $CHART_ARCHIVE to $TARGET_OCI"
                SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
                REPLICATED_CHARTS+=("$name:$ACTUAL_VERSION")
                TARGET_EXISTING["${name}:${ACTUAL_VERSION}"]=1
                TARGET_EXISTING["${name}:${actual_version_tag}"]=1
            else
                log "ERROR: Failed to push $CHART_ARCHIVE to $TARGET_OCI"
                FAILED_COUNT=$((FAILED_COUNT + 1))
                FAILED_CHARTS+=("$name:$ACTUAL_VERSION (push failed)")
            fi
        fi
        
        # Clean up so it doesn't affect subsequent runs with same chart name
        rm -f "$CHART_ARCHIVE"
    else
        log "ERROR: Chart archive for $name was not found after pull operation."
        FAILED_COUNT=$((FAILED_COUNT + 1))
        FAILED_CHARTS+=("$name:$display_version (archive not found)")
    fi

done

log "--- Helm Replication Summary ---"
log "Total Charts Attempted: $TOTAL_CHARTS"
log "Successfully Replicated: $SUCCESS_COUNT"
log "Skipped (Already Existed): $SKIPPED_COUNT"
log "Failed to Replicate: $FAILED_COUNT"

if [[ ${#REPLICATED_CHARTS[@]} -gt 0 ]]; then
    log "--- Replicated Chart Versions ---"
    for chart in "${REPLICATED_CHARTS[@]}"; do
        log "  - $chart"
    done
fi

if [[ ${#SKIPPED_CHARTS[@]} -gt 0 ]]; then
    log "--- Skipped Chart Versions ---"
    for chart in "${SKIPPED_CHARTS[@]}"; do
        log "  - $chart"
    done
fi

if [[ ${#FAILED_CHARTS[@]} -gt 0 ]]; then
    log "--- Failed Charts ---"
    for chart in "${FAILED_CHARTS[@]}"; do
        log "  - $chart"
    done
fi

log "Files currently in $IMAGE_DIR:"
ls -1 "$IMAGE_DIR" | while read -r f; do
    log "  - $f"
done

log "Detailed execution log: $LOG_FILE"
