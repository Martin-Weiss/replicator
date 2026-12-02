#!/usr/bin/env bash

# run-fetch.sh
# Convenience wrapper to run the fetch-image.txt.sh script inside the replicator container.

set -euo pipefail

CONFIG_FILE="config.yaml"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: $CONFIG_FILE not found in the current directory."
    exit 1
fi

IMAGE_NAME=$(grep "^image_name:" "$CONFIG_FILE" | sed -E 's/^image_name:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
IMAGE_NAME=${IMAGE_NAME:-"replicator:latest"}

# Ensure images directory exists before mounting
mkdir -p "$(pwd)/images"

echo "Running fetch-image.txt.sh inside the $IMAGE_NAME container..."

podman run --rm -it \
  -v /etc/ssl/ca-bundle.pem:/etc/ssl/ca-bundle.pem:ro \
  -v "$(pwd)/config.yaml:/app/config.yaml:ro" \
  -v "$(pwd)/images:/app/images" \
  "$IMAGE_NAME" \
  ./fetch-image.txt.sh
