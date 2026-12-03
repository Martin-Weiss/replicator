#!/bin/bash

# Create images directory
mkdir -p images

CONFIG_FILE="config.yaml"
LOG_FILE="fetch_run.log"

while getopts "c:h" opt; do
    case ${opt} in
        c ) CONFIG_FILE=$OPTARG ;;
        h ) echo "Usage: $0 [-c <config.yaml>]"; exit 1 ;;
        * ) echo "Usage: $0 [-c <config.yaml>]"; exit 1 ;;
    esac
done
shift $((OPTIND -1))

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Configuration file '$CONFIG_FILE' not found."
    exit 1
fi

> "$LOG_FILE"

log() {
    local msg="$1"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$ts] $msg" | tee -a "$LOG_FILE"
}

AWK_SCRIPT='
/^rke2_versions:/ { val=$0; sub(/^rke2_versions:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "RKE2_VERSIONS=\"" val "\"" }
/^k3s_versions:/ { val=$0; sub(/^k3s_versions:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "K3S_VERSIONS=\"" val "\"" }
/^rancher_versions:/ { val=$0; sub(/^rancher_versions:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "RANCHER_VERSIONS=\"" val "\"" }
/^harvester_versions:/ { val=$0; sub(/^harvester_versions:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "HARVESTER_VERSIONS=\"" val "\"" }
/^prime:/ { val=$0; sub(/^prime:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "PRIME=\"" val "\"" }
/^harvesterprime:/ { val=$0; sub(/^harvesterprime:[ \t]*/, "", val); gsub(/["\x27]/, "", val); print "HARVESTERPRIME=\"" val "\"" }
'

EVAL_CMD=$(awk "$AWK_SCRIPT" "$CONFIG_FILE")
eval "$EVAL_CMD"

# Default PRIME to false if not set
PRIME="${PRIME:-false}"

download_list() {
    local url="$1"
    local dest="$2"
    if ! wget -q -N "$url" -O "$dest"; then
        log "ERROR: Failed to download from $url"
        rm -f "$dest"
        exit 1
    fi
    if [[ ! -s "$dest" ]]; then
        log "ERROR: Downloaded file is empty or missing: $dest (URL: $url)"
        rm -f "$dest"
        exit 1
    fi
}

log "Fetching image lists into 'images' directory..."

# RKE2
for RKE2_VERSION in $RKE2_VERSIONS; do
    log "Fetching RKE2 $RKE2_VERSION..."
    
    if [ "$PRIME" = "true" ]; then
        RKE2_VERSION_ENCODED="${RKE2_VERSION//+/%2B}"
        download_list "https://prime.ribs.rancher.io/rke2/$RKE2_VERSION_ENCODED/rke2-images-all.linux-amd64.txt" "images/rke2-images.linux-amd64-$RKE2_VERSION.txt"
        sed -i.bak 's/docker.io/registry.rancher.com/g' images/rke2-images.linux-amd64-$RKE2_VERSION.txt
        rm -f images/rke2-images.linux-amd64-$RKE2_VERSION.txt.bak
    else
        download_list "https://github.com/rancher/rke2/releases/download/$RKE2_VERSION/rke2-images-all.linux-amd64.txt" "images/rke2-images.linux-amd64-$RKE2_VERSION.txt"
    fi

    # missing images for rancher based upgrade or deployment
    MINUS_VERSION=$(echo $RKE2_VERSION | sed 's/+/-/g')
    if [ "$PRIME" = "true" ]; then
        echo "registry.rancher.com/rancher/system-agent-installer-rke2:$MINUS_VERSION" > images/system-agent-installer-$MINUS_VERSION.txt
        echo "registry.rancher.com/rancher/rke2-upgrade:$MINUS_VERSION" > images/rke2-upgrade-images-$MINUS_VERSION.txt
    else
        echo "docker.io/rancher/system-agent-installer-rke2:$MINUS_VERSION" > images/system-agent-installer-$MINUS_VERSION.txt
        echo "docker.io/rancher/rke2-upgrade:$MINUS_VERSION" > images/rke2-upgrade-images-$MINUS_VERSION.txt
    fi
done

# K3S
for K3S_VERSION in $K3S_VERSIONS; do
    log "Fetching K3S $K3S_VERSION..."
    
    if [ "$PRIME" = "true" ]; then
        K3S_VERSION_ENCODED="${K3S_VERSION//+/%2B}"
        download_list "https://prime.ribs.rancher.io/k3s/$K3S_VERSION_ENCODED/k3s-images.txt" "images/k3s-images-$K3S_VERSION.txt"
        sed -i.bak 's/docker.io/registry.rancher.com/g' images/k3s-images-$K3S_VERSION.txt
        rm -f images/k3s-images-$K3S_VERSION.txt.bak
    else
        download_list "https://github.com/k3s-io/k3s/releases/download/$K3S_VERSION/k3s-images.txt" "images/k3s-images-$K3S_VERSION.txt"
    fi

    # missing images for rancher based upgrade or deployment
    MINUS_VERSION=$(echo $K3S_VERSION | sed 's/+/-/g')
    if [ "$PRIME" = "true" ]; then
        echo "registry.rancher.com/rancher/system-agent-installer-k3s:$MINUS_VERSION" > images/system-agent-installer-$MINUS_VERSION.txt
        echo "registry.rancher.com/rancher/k3s-upgrade:$MINUS_VERSION" > images/k3s-upgrade-images-$MINUS_VERSION.txt
    else
        echo "docker.io/rancher/system-agent-installer-k3s:$MINUS_VERSION" > images/system-agent-installer-$MINUS_VERSION.txt
        echo "docker.io/rancher/k3s-upgrade:$MINUS_VERSION" > images/k3s-upgrade-images-$MINUS_VERSION.txt
    fi
done

# Rancher
for RANCHER_VERSION in $RANCHER_VERSIONS; do
    log "Fetching Rancher $RANCHER_VERSION..."
    if [ "$PRIME" = "true" ]; then
        download_list "https://prime.ribs.rancher.io/rancher/$RANCHER_VERSION/rancher-images.txt" "images/rancher-images-$RANCHER_VERSION.txt"
        sed -i.bak "s#^#registry.rancher.com/#g" images/rancher-images-$RANCHER_VERSION.txt
    else
        download_list "https://github.com/rancher/rancher/releases/download/$RANCHER_VERSION/rancher-images.txt" "images/rancher-images-$RANCHER_VERSION.txt"
        sed -i.bak "s#^#docker.io/#g" images/rancher-images-$RANCHER_VERSION.txt
    fi
    rm -f images/rancher-images-$RANCHER_VERSION.txt.bak
done

# Harvester
for HARVESTER_VERSION in $HARVESTER_VERSIONS; do
    log "Fetching Harvester $HARVESTER_VERSION..."
    
    if [ "$HARVESTERPRIME" = "true" ]; then
        HARVESTER_VERSION_ENCODED="${HARVESTER_VERSION//+/%2B}"
    	download_list "https://prime.ribs.rancher.io/suse-virtualization/$HARVESTER_VERSION_ENCODED/suse-virtualization-images-list-amd64.txt" "images/harvester-$HARVESTER_VERSION.txt"
    else
    	download_list "https://github.com/harvester/harvester/releases/download/$HARVESTER_VERSION/harvester-images-list-amd64.txt" "images/harvester-$HARVESTER_VERSION.txt"
    fi
    sed -i.bak 's/^ .*//g' images/harvester-$HARVESTER_VERSION.txt
    sed -i.bak 's/^#.*//g' images/harvester-$HARVESTER_VERSION.txt
    sed -i.bak '/^$/d' images/harvester-$HARVESTER_VERSION.txt
    rm -f images/harvester-$HARVESTER_VERSION.txt.bak 

done
log "Fetch complete! Images are stored in the 'images' directory."
