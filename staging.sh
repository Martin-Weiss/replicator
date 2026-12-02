#!/usr/bin/env bash

# staging.sh
# Promote OCI artifacts between stages inside a target registry

set -euo pipefail

# Configuration and Global Variables
CONFIG_FILE="config.yaml"
LOG_FILE="staging_run.log"
SUCCESS_FILE="staging_success.log"
FAILED_FILE="staging_failed.log"

usage() {
    echo "Usage: $0 [-c <config.yaml>] <target_stage>"
    echo ""
    echo "Example:"
    echo "  $0 -c myconfig.yaml rke-test"
    echo ""
    echo "Description:"
    echo "  This script promotes images within the target registry between configured stages."
    echo "  Stages must be defined in the YAML file as a list under 'stages'."
    echo ""
    echo "  If 'stages: [rke-test, rke-int, rke-prod]' is defined:"
    echo "  - 'staging.sh rke-test' copies target_registry/<ext-reg>/<image> to target_registry/rke-test/<ext-reg>/<image>"
    echo "  - 'staging.sh rke-int'  copies target_registry/rke-test/<ext-reg>/<image> to target_registry/rke-int/<ext-reg>/<image>"
    echo "  - 'staging.sh rke-prod' copies target_registry/rke-int/<ext-reg>/<image> to target_registry/rke-prod/<ext-reg>/<image>"
    exit 1
}

# Parse command line arguments
while getopts "c:h" opt; do
    case ${opt} in
        c ) CONFIG_FILE=$OPTARG ;;
        h ) usage ;;
        * ) usage ;;
    esac
done
shift $((OPTIND -1))

TARGET_STAGE="${1:-}"

if [[ -z "$TARGET_STAGE" ]]; then
    echo "ERROR: Missing required argument <target_stage>."
    usage
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Configuration file '$CONFIG_FILE' not found."
    exit 1
fi

# Ensure regctl is installed
if ! command -v regctl &> /dev/null; then
    echo "ERROR: 'regctl' is required but not installed."
    exit 1
fi

# Initialize Log Files
> "$LOG_FILE"
> "$SUCCESS_FILE"
> "$FAILED_FILE"

log() {
    local msg="$1"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] $msg" | tee -a "$LOG_FILE"
}

log "Starting staging process for target stage: $TARGET_STAGE"
log "Using config file: $CONFIG_FILE"

# Create a temporary directory for regctl configuration
REGCTL_CONF_DIR=$(mktemp -d)
JOBS_FILE=$(mktemp)
REPOS_FILE=$(mktemp)
TAGS_TEMP_FILE=$(mktemp)
trap 'rm -rf "$REGCTL_CONF_DIR" "$JOBS_FILE" "$REPOS_FILE" "$TAGS_TEMP_FILE"' EXIT
chmod 777 "$REGCTL_CONF_DIR"

# Defaults for configuration
PARALLEL_JOBS=1
PARALLEL_TAG_JOBS=1
ARCHITECTURES=()
STAGES=()

# Parse YAML config for target registry, regctl image, concurrency, architectures, stages, and logins
AWK_SCRIPT='
/^target_registry:/ {
    val = $0; sub(/^target_registry:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "TARGET_REGISTRY=\"" val "\""
}
/^parallel_jobs:/ {
    val = $2; gsub(/["\x27]/, "", val);
    print "PARALLEL_JOBS=\"" val "\""
}
/^parallel_tag_jobs:/ {
    val = $2; gsub(/["\x27]/, "", val);
    print "PARALLEL_TAG_JOBS=\"" val "\""
}
/^architectures:[ \t]*$/ { in_arch=1; next }
/^[a-zA-Z_-]+:/ && !/^architectures:/ { in_arch=0 }
in_arch && /^[ \t]+-[ \t]+/ {
    val = $0; sub(/^[ \t]+-[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "ARCHITECTURES+=(\"" val "\")"
}
/^stages:[ \t]*$/ { in_stages=1; next }
/^[a-zA-Z_-]+:/ && !/^stages:/ { in_stages=0 }
in_stages && /^[ \t]+-[ \t]+/ {
    val = $0; sub(/^[ \t]+-[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "STAGES+=(\"" val "\")"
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
        print "set -o pipefail; HOME=\"$REGCTL_CONF_DIR\" regctl registry login \"" reg "\" -u \"" user "\" -p \"" pass "\" 2>&1 | tee -a \"$LOG_FILE\" || echo \"Failed to login to " reg "\" | tee -a \"$LOG_FILE\""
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

# Determine Source Prefix based on Stages
SOURCE_PREFIX=""
STAGE_FOUND=0
for i in "${!STAGES[@]}"; do
    if [[ "${STAGES[$i]}" == "$TARGET_STAGE" ]]; then
        STAGE_FOUND=1
        if [[ $i -gt 0 ]]; then
            SOURCE_PREFIX="${STAGES[$((i-1))]}"
        fi
        break
    fi
done

if [[ $STAGE_FOUND -eq 0 ]]; then
    log "ERROR: Target stage '$TARGET_STAGE' is not defined in the 'stages' list in $CONFIG_FILE."
    exit 1
fi

if [[ -z "$SOURCE_PREFIX" ]]; then
    log "Promotion Source: $TARGET_REGISTRY root (initial stage)"
else
    log "Promotion Source: $TARGET_REGISTRY/$SOURCE_PREFIX"
fi
log "Promotion Target: $TARGET_REGISTRY/$TARGET_STAGE"

PLATFORM_ARGS=""
if [[ ${#ARCHITECTURES[@]} -gt 0 ]]; then
    for arch in "${ARCHITECTURES[@]}"; do
        PLATFORM_ARGS="$PLATFORM_ARGS --platform $arch"
    done
fi

IMAGE_DIR="images"
if [[ ! -d "$IMAGE_DIR" ]] || ! ls "$IMAGE_DIR"/*.txt >/dev/null 2>&1; then
    log "ERROR: No .txt files found in '$IMAGE_DIR/' directory."
    exit 1
fi

# Extract only the list of external registries from the txt files
EXTERNAL_REGISTRIES=$(cat "$IMAGE_DIR"/*.txt | grep -v '^[[:space:]]*$' | grep -v '^#' | awk -F/ '{print $1}' | sort -u)
if [[ -z "$EXTERNAL_REGISTRIES" ]]; then
    log "No valid external registries found in the '$IMAGE_DIR/' text files."
    exit 0
fi
log "External Registries identified: $(echo $EXTERNAL_REGISTRIES | tr '\n' ' ')"

# 1. Fetch ALL repositories once using repo ls
log "Fetching repository list from target registry to discovery existing images..."
ALL_REPOS_FILE=$(mktemp)
# Append to the trap
trap 'rm -rf "$REGCTL_CONF_DIR" "$JOBS_FILE" "$REPOS_FILE" "$TAGS_TEMP_FILE" "$ALL_REPOS_FILE" "$SOURCE_REPOS_FILE" "$TARGET_REPOS_FILE"' EXIT

if ! HOME="$REGCTL_CONF_DIR" regctl repo ls "$TARGET_REGISTRY" > "$ALL_REPOS_FILE" 2> >(tee -a "$LOG_FILE" >&2); then
    log "ERROR: Failed to list repositories from $TARGET_REGISTRY. Check log for details."
    exit 1
fi

SOURCE_REPOS_FILE=$(mktemp)
TARGET_REPOS_FILE=$(mktemp)

# Filter the repos for our source and target stages
# We only care about repos that belong to our EXTERNAL_REGISTRIES
for REG in $EXTERNAL_REGISTRIES; do
    if [[ -z "$SOURCE_PREFIX" ]]; then
        SRC_MATCH="^${REG}/"
    else
        SRC_MATCH="^${SOURCE_PREFIX}/${REG}/"
    fi
    DST_MATCH="^${TARGET_STAGE}/${REG}/"
    
    grep "$SRC_MATCH" "$ALL_REPOS_FILE" >> "$SOURCE_REPOS_FILE" || true
    grep "$DST_MATCH" "$ALL_REPOS_FILE" >> "$TARGET_REPOS_FILE" || true
done

SRC_REPO_COUNT=$(wc -l < "$SOURCE_REPOS_FILE" | awk '{print $1}')
DST_REPO_COUNT=$(wc -l < "$TARGET_REPOS_FILE" | awk '{print $1}')

log "Found $SRC_REPO_COUNT source repositories and $DST_REPO_COUNT target repositories to inspect."

if [[ $SRC_REPO_COUNT -eq 0 ]]; then
    log "No source repositories found for the defined registries in the source stage. Nothing to promote."
    exit 0
fi

# 2. Fetch tags concurrently for SOURCE repos
log "Fetching tags for source stage concurrently ($PARALLEL_TAG_JOBS at a time)..."
SOURCE_TAGS_FILE=$(mktemp)
export REGCTL_CONF_DIR LOG_FILE TARGET_REGISTRY
xargs -P "$PARALLEL_TAG_JOBS" -n 1 bash -c '
    REPO="$1"
    tags=$(HOME="$REGCTL_CONF_DIR" regctl tag ls "${TARGET_REGISTRY}/${REPO}" 2> >(tee -a "$LOG_FILE" >&2) || true)
    for tag in $tags; do
        echo "${REPO}:${tag}"
    done
' _ < "$SOURCE_REPOS_FILE" > "$SOURCE_TAGS_FILE"

# 3. Fetch tags concurrently for TARGET repos
declare -A TARGET_EXISTING=()
if [[ $DST_REPO_COUNT -gt 0 ]]; then
    log "Fetching tags for destination stage concurrently ($PARALLEL_TAG_JOBS at a time)..."
    xargs -P "$PARALLEL_TAG_JOBS" -n 1 bash -c '
        REPO="$1"
        tags=$(HOME="$REGCTL_CONF_DIR" regctl tag ls "${TARGET_REGISTRY}/${REPO}" 2> >(tee -a "$LOG_FILE" >&2) || true)
        for tag in $tags; do
            echo "${REPO}:${tag}"
        done
    ' _ < "$TARGET_REPOS_FILE" > "$TAGS_TEMP_FILE"

    while IFS= read -r repotag; do
        if [[ -n "$repotag" ]]; then
            TARGET_EXISTING["$repotag"]=1
        fi
    done < "$TAGS_TEMP_FILE"
fi

declare -a MISSING_IMAGES=()
log "Comparing source images with target stage tags..."

TOTAL_SOURCES=0
while IFS= read -r src_repotag; do
    if [[ -z "$src_repotag" ]]; then continue; fi
    TOTAL_SOURCES=$((TOTAL_SOURCES + 1))
    
    # Calculate what the destination repotag should be
    if [[ -z "$SOURCE_PREFIX" ]]; then
        # From root to TARGET_STAGE
        dst_repotag="${TARGET_STAGE}/${src_repotag}"
    else
        # From SOURCE_PREFIX to TARGET_STAGE
        # Strip the SOURCE_PREFIX/ and prepend TARGET_STAGE/
        dst_repotag="${TARGET_STAGE}/${src_repotag#$SOURCE_PREFIX/}"
    fi

    # The actual full image paths for regctl
    SRC_FULL="${TARGET_REGISTRY}/${src_repotag}"
    DST_FULL="${TARGET_REGISTRY}/${dst_repotag}"

    if [[ -n "${TARGET_EXISTING[$dst_repotag]:-}" ]]; then
        # log "SKIP: Already exists in stage -> $DST_FULL"
        : # Skip verbose logging of skips unless debugging
    else
        log "MISSING: Will promote -> $DST_FULL"
        echo "$SRC_FULL|$DST_FULL" >> "$JOBS_FILE"
        MISSING_IMAGES+=("$SRC_FULL")
    fi
done < "$SOURCE_TAGS_FILE"

MISSING_COUNT=${#MISSING_IMAGES[@]}
if [[ $MISSING_COUNT -eq 0 ]]; then
    log "All $TOTAL_SOURCES images are already present in the '$TARGET_STAGE' stage. Nothing to promote."
else
    log "Starting concurrent promotion of $MISSING_COUNT images ($PARALLEL_JOBS at a time)..."

    export REGCTL_CONF_DIR PLATFORM_ARGS LOG_FILE SUCCESS_FILE FAILED_FILE

    xargs -P "$PARALLEL_JOBS" -n 1 bash -c '
        set -o pipefail
        INPUT="$1"
        SRC="${INPUT%|*}"
        TARGET_IMAGE="${INPUT#*|}"
        
        ts=$(date "+%Y-%m-%d %H:%M:%S")
        echo "[$ts] PROMOTING: $SRC -> $TARGET_IMAGE" | tee -a "$LOG_FILE"
        
        if HOME="$REGCTL_CONF_DIR" regctl image copy $PLATFORM_ARGS --digest-tags "$SRC" "$TARGET_IMAGE" 2>&1 | tee -a "$LOG_FILE"; then
            ts=$(date "+%Y-%m-%d %H:%M:%S")
            echo "[$ts] SUCCESS: Promoted to $TARGET_IMAGE" | tee -a "$LOG_FILE"
            echo "$SRC -> $TARGET_IMAGE" >> "$SUCCESS_FILE"
        else
            ts=$(date "+%Y-%m-%d %H:%M:%S")
            echo "[$ts] FAILED: Could not promote to $TARGET_IMAGE" | tee -a "$LOG_FILE"
            echo "$SRC -> $TARGET_IMAGE" >> "$FAILED_FILE"
        fi
    ' _ < "$JOBS_FILE"
fi

SUCCESS_COUNT=$(wc -l < "$SUCCESS_FILE" | awk '{print $1}')
FAILED_COUNT=$(wc -l < "$FAILED_FILE" | awk '{print $1}')

log "--- Staging Summary ---"
log "Total Images Checked: $TOTAL_SOURCES"
log "Total Images Attempted: $MISSING_COUNT"
log "Successfully Promoted: $SUCCESS_COUNT"
log "Failed to Promote: $FAILED_COUNT"
log "Detailed execution log: $LOG_FILE"
log "Success log: $SUCCESS_FILE"
log "Failed log: $FAILED_FILE"

# Output list of detected source registries
log "--- Source Registries Detected ---"
for reg in $EXTERNAL_REGISTRIES; do
    log "  - $reg"
done

# Generate and display example RKE2 registries.yaml for this stage
REGISTRIES_EXAMPLE_FILE="registries-${TARGET_STAGE}.yaml.example"
cat <<EOF > "$REGISTRIES_EXAMPLE_FILE"
# /etc/rancher/rke2/registries.yaml
# Place this file on each RKE2 node in the '${TARGET_STAGE}' environment to pull images
# from '${TARGET_REGISTRY}' under the '${TARGET_STAGE}' stage prefix.

mirrors:
EOF

for reg in $EXTERNAL_REGISTRIES; do
    if [[ "$reg" == "docker.io" ]]; then
        cat <<EOF >> "$REGISTRIES_EXAMPLE_FILE"
  "$reg":
    endpoint:
      - "https://${TARGET_REGISTRY}/v2/"
    rewrite:
      "^(?:library|)(.*)": "${TARGET_STAGE}/${reg}/\$1"
EOF
    else
        cat <<EOF >> "$REGISTRIES_EXAMPLE_FILE"
  "$reg":
    endpoint:
      - "https://${TARGET_REGISTRY}"
    rewrite:
      "^(.*)$": "${TARGET_STAGE}/${reg}/\$1"
EOF
    fi
done

cat <<EOF >> "$REGISTRIES_EXAMPLE_FILE"
configs:
  "${TARGET_REGISTRY}":
    # auth:
    #   username: "your-username"
    #   password: "your-password"
    tls:
      # ca_file: "/etc/rancher/rke2/registry-ca.pem"
      insecure_skip_verify: false
EOF

log "--- Example RKE2 Registries Configuration for '${TARGET_STAGE}' (saved to $REGISTRIES_EXAMPLE_FILE) ---"
cat "$REGISTRIES_EXAMPLE_FILE" | tee -a "$LOG_FILE"
