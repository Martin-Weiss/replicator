#!/usr/bin/env bash

# replicator.sh
# Replicate OCI artifacts from source registries to a target registry

set -euo pipefail

# Configuration and Global Variables
CONFIG_FILE="config.yaml"
LOG_FILE="replicator_run.log"
SUCCESS_FILE="replicator_success.log"
FAILED_FILE="replicator_failed.log"

usage() {
    echo "Usage: $0 [-c <config.yaml>]"
    echo ""
    echo "Example:"
    echo "  $0 -c myconfig.yaml"
    echo ""
    echo "Description:"
    echo "  This script scans the 'images/' sub-directory for text files containing lists of images,"
    echo "  compares them against the target registry by listing existing tags,"
    echo "  finds the missing images, and replicates them concurrently using regctl via Podman."
    echo ""
    echo "  Target registry, architectures, concurrency, and credentials must be configured in the YAML."
    echo "  The target_registry in the config should only be the hostname (e.g. myregistry.local)."
    echo "  The target project/namespace will automatically be the source registry's FQDN."
    echo "  Example: source 'registry01.suse/folder/image:tag' becomes"
    echo "           'myregistry.local/registry01.suse/folder/image:tag'"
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

log "Starting replication process."
log "Using config file: $CONFIG_FILE"

# Create a temporary directory for regctl configuration to persist logins during script execution
REGCTL_CONF_DIR=$(mktemp -d)
JOBS_FILE=$(mktemp)
trap 'rm -rf "$REGCTL_CONF_DIR" "$JOBS_FILE"' EXIT
# Make the directory readable/writable by the podman container user
chmod 777 "$REGCTL_CONF_DIR"

# Wrapper to execute regctl within the Podman container
run_regctl() {
    HOME="$REGCTL_CONF_DIR" regctl "$@"
}

# Defaults for configuration
PARALLEL_JOBS=1
ARCHITECTURES=()

# Parse YAML config for target registry, regctl image, concurrency, architectures, and logins
# We use awk to generate bash commands that we will evaluate.
AWK_SCRIPT='
/^target_registry:/ {
    val = $0; sub(/^target_registry:[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "TARGET_REGISTRY=\"" val "\""
}
/^parallel_jobs:/ {
    val = $2; gsub(/["\x27]/, "", val);
    print "PARALLEL_JOBS=\"" val "\""
}
/^architectures:[ \t]*$/ { in_arch=1; next }
/^[a-zA-Z_-]+:/ && !/^architectures:/ { in_arch=0 }
in_arch && /^[ \t]+-[ \t]+/ {
    val = $0; sub(/^[ \t]+-[ \t]*/, "", val); gsub(/["\x27]/, "", val);
    print "ARCHITECTURES+=(\"" val "\")"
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

# Evaluate the generated script to set TARGET_REGISTRY, REGCTL_IMAGE, PARALLEL_JOBS, ARCHITECTURES, and perform logins
EVAL_CMD=$(awk "$AWK_SCRIPT" "$CONFIG_FILE")
eval "$EVAL_CMD"

if [[ -z "${TARGET_REGISTRY:-}" ]]; then
    log "ERROR: target_registry not defined in $CONFIG_FILE"
    exit 1
fi

# Remove trailing slash if present
TARGET_REGISTRY="${TARGET_REGISTRY%/}"
log "Target Registry: $TARGET_REGISTRY"
log "Parallel Jobs: $PARALLEL_JOBS"

PLATFORM_ARGS=""
if [[ ${#ARCHITECTURES[@]} -gt 0 ]]; then
    for arch in "${ARCHITECTURES[@]}"; do
        PLATFORM_ARGS="$PLATFORM_ARGS --platform $arch"
    done
    log "Architectures: ${ARCHITECTURES[*]}"
else
    log "Architectures: ALL (no filtering)"
fi

# Read and consolidate input files from images/ directory
# Ignores empty lines and comments, yielding a unique set of images
IMAGE_DIR="images"

if [[ ! -d "$IMAGE_DIR" ]] || ! ls "$IMAGE_DIR"/*.txt >/dev/null 2>&1; then
    log "ERROR: No .txt files found in '$IMAGE_DIR/' directory. Please populate it first (e.g. using fetch-images.sh)."
    exit 1
fi

SOURCE_IMAGES=$(cat "$IMAGE_DIR"/*.txt | grep -v '^[[:space:]]*$' | grep -v '^#' | sort -u)

if [[ -z "$SOURCE_IMAGES" ]]; then
    log "No valid images found in the '$IMAGE_DIR/' text files."
    exit 0
fi

TOTAL_SOURCES=$(echo "$SOURCE_IMAGES" | wc -l | awk '{print $1}')
log "Found $TOTAL_SOURCES unique images in input files."
UNIQUE_SOURCE_REGISTRIES=$(echo "$SOURCE_IMAGES" | awk -F/ '{print $1}' | sort -u)

declare -A SOURCE_TO_TARGET=()
declare -A TARGET_REPOS=()

# Determine necessary target repositories based on the requested source images
for SRC in $SOURCE_IMAGES; do
    # Target structure: target-registry/<source-registry-fqdn>/<source-image-folder>/<source-image-name>:tag
    TARGET_IMAGE="${TARGET_REGISTRY}/${SRC}"
    SOURCE_TO_TARGET["$SRC"]="$TARGET_IMAGE"
    
    # Extract the repository without the tag to list all tags for it
    TARGET_REPO="${TARGET_IMAGE%:*}"
    TARGET_REPOS["$TARGET_REPO"]=1
done

declare -A TARGET_EXISTING=()
log "Fetching existing tags from target registry for pre-comparison..."

for REPO in "${!TARGET_REPOS[@]}"; do
    # 'regctl tag ls' returns one tag per line.
    # If the repository does not exist, the command will error out, which simply means no tags exist.
    tags=$(run_regctl tag ls "$REPO" 2>/dev/null || true)
    for tag in $tags; do
        TARGET_EXISTING["${REPO}:${tag}"]=1
    done
done

declare -a MISSING_IMAGES=()
log "Comparing source images with target registry tags..."

for SRC in $SOURCE_IMAGES; do
    TARGET_IMAGE="${SOURCE_TO_TARGET[$SRC]}"
    
    # Check if the specific TARGET_IMAGE exists in our fetched cache
    if [[ -n "${TARGET_EXISTING[$TARGET_IMAGE]:-}" ]]; then
        log "SKIP: Already exists on target -> $TARGET_IMAGE"
    else
        log "MISSING: Will replicate -> $TARGET_IMAGE"
        MISSING_IMAGES+=("$SRC")
    fi
done

# Replicate missing images
MISSING_COUNT=${#MISSING_IMAGES[@]}
if [[ $MISSING_COUNT -eq 0 ]]; then
    log "All $TOTAL_SOURCES images are already present on the target registry. Nothing to replicate."
else
    log "Starting concurrent replication of $MISSING_COUNT missing images ($PARALLEL_JOBS at a time)..."

    # Prepare the jobs file for xargs
    for SRC in "${MISSING_IMAGES[@]}"; do
        echo "$SRC|${SOURCE_TO_TARGET[$SRC]}" >> "$JOBS_FILE"
    done

    # Export variables needed by xargs subshell
    export REGCTL_CONF_DIR PLATFORM_ARGS LOG_FILE SUCCESS_FILE FAILED_FILE

    # Run copies in parallel processes using xargs
    xargs -P "$PARALLEL_JOBS" -n 1 -I {} bash -c '
        set -o pipefail
        INPUT="{}"
        SRC="${INPUT%|*}"
        TARGET_IMAGE="${INPUT#*|}"
        
        ts=$(date "+%Y-%m-%d %H:%M:%S")
        echo "[$ts] COPYING: $SRC -> $TARGET_IMAGE" | tee -a "$LOG_FILE"
        
        # Intentionally unquoted $PLATFORM_ARGS to expand into multiple parameters
        if HOME="$REGCTL_CONF_DIR" regctl image copy $PLATFORM_ARGS --digest-tags "$SRC" "$TARGET_IMAGE" 2>&1 | tee -a "$LOG_FILE"; then
            ts=$(date "+%Y-%m-%d %H:%M:%S")
            echo "[$ts] SUCCESS: Replicated to $TARGET_IMAGE" | tee -a "$LOG_FILE"
            echo "$SRC -> $TARGET_IMAGE" >> "$SUCCESS_FILE"
        else
            ts=$(date "+%Y-%m-%d %H:%M:%S")
            echo "[$ts] FAILED: Could not replicate to $TARGET_IMAGE" | tee -a "$LOG_FILE"
            echo "$SRC -> $TARGET_IMAGE" >> "$FAILED_FILE"
        fi
    ' < "$JOBS_FILE"
fi

# Final Summary
SUCCESS_COUNT=$(wc -l < "$SUCCESS_FILE" | awk '{print $1}')
FAILED_COUNT=$(wc -l < "$FAILED_FILE" | awk '{print $1}')

log "--- Replication Summary ---"
log "Total Images Checked: $TOTAL_SOURCES"
log "Total Missing Images Attempted: $MISSING_COUNT"
log "Successfully Replicated: $SUCCESS_COUNT"
log "Failed to Replicate: $FAILED_COUNT"
log "Detailed execution log: $LOG_FILE"
log "Success log: $SUCCESS_FILE"
log "Failed log: $FAILED_FILE"

# Output list of detected source registries
log "--- Source Registries Detected ---"
for reg in $UNIQUE_SOURCE_REGISTRIES; do
    log "  - $reg"
done

# Generate and display example RKE2 registries.yaml
REGISTRIES_EXAMPLE_FILE="registries.yaml.example"
cat << 'EOF' > "$REGISTRIES_EXAMPLE_FILE"
# /etc/rancher/rke2/registries.yaml
# Place this file on each RKE2 node to pull images through the target registry mirror.
# If using a staged environment (e.g., rke-test, rke-prod), prefix the rewrite destination:
#   "^(.*)$": "<stage>/<registry>/$1"

mirrors:
EOF

for reg in $UNIQUE_SOURCE_REGISTRIES; do
    if [[ "$reg" == "docker.io" ]]; then
        cat <<EOF >> "$REGISTRIES_EXAMPLE_FILE"
  "$reg":
    endpoint:
      - "https://${TARGET_REGISTRY}/v2/"
    rewrite:
      "^(?:library|)(.*)": "${reg}/\$1"
EOF
    else
        cat <<EOF >> "$REGISTRIES_EXAMPLE_FILE"
  "$reg":
    endpoint:
      - "https://${TARGET_REGISTRY}"
    rewrite:
      "^(.*)$": "${reg}/\$1"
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

log "--- Example RKE2 Registries Configuration (saved to $REGISTRIES_EXAMPLE_FILE) ---"
cat "$REGISTRIES_EXAMPLE_FILE" | tee -a "$LOG_FILE"
