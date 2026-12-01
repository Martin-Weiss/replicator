#!/usr/bin/env bash

# build.sh
# Convenience wrapper to build the replicator container image using Podman.

set -euo pipefail

CONFIG_FILE="config.yaml"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: $CONFIG_FILE not found."
    echo "Please copy config.yaml.example to config.yaml and configure it."
    exit 1
fi

# Extract variables from config.yaml
IMAGE_NAME=$(grep "^image_name:" "$CONFIG_FILE" | sed -E 's/^image_name:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
BASE_IMAGE=$(grep "^base_image:" "$CONFIG_FILE" | sed -E 's/^base_image:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
REGCTL_VERSION=$(grep "^regctl_version:" "$CONFIG_FILE" | sed -E 's/^regctl_version:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
HELM_VERSION=$(grep "^helm_version:" "$CONFIG_FILE" | sed -E 's/^helm_version:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true

# Set defaults if not found
IMAGE_NAME=${IMAGE_NAME:-"replicator:latest"}
BASE_IMAGE=${BASE_IMAGE:-"registry.suse.com/bci/bci-base:16.1"}
REGCTL_VERSION=${REGCTL_VERSION:-"v0.11.7"}
HELM_VERSION=${HELM_VERSION:-"v4.3.2"}

echo "Building the $IMAGE_NAME container image..."
echo "  Base Image: $BASE_IMAGE"
echo "  Regctl Version: $REGCTL_VERSION"
echo "  Helm Version: $HELM_VERSION"

podman build \
  --build-arg "BASE_IMAGE=$BASE_IMAGE" \
  --build-arg "REGCTL_VERSION=$REGCTL_VERSION" \
  --build-arg "HELM_VERSION=$HELM_VERSION" \
  -t "$IMAGE_NAME" .

echo ""
echo "Build complete. You can now use the wrapper scripts:"
echo "  ./run-fetch.sh"
echo "  ./run-helm-replicate.sh"
echo "  ./run-replicate.sh"
echo "  ./run-stage.sh <target_stage>"
