#!/usr/bin/env bash

# run-replicate.sh
# Convenience wrapper to run the replicator.sh script inside the replicator container.

set -euo pipefail

if [[ ! -f "config.yaml" ]]; then
    echo "ERROR: config.yaml not found in the current directory."
    echo "Please copy config.yaml.example to config.yaml and configure it."
    exit 1
fi

IMAGE_NAME=$(grep "^image_name:" "config.yaml" | sed -E 's/^image_name:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
IMAGE_NAME=${IMAGE_NAME:-"replicator:latest"}

# Ensure images directory exists
mkdir -p "$(pwd)/images"

echo "Running replicator.sh inside the $IMAGE_NAME container..."

podman run --rm -it \
  -v /etc/ssl/ca-bundle.pem:/etc/ssl/ca-bundle.pem:ro \
  -v "$(pwd)/config.yaml:/app/config.yaml:ro" \
  -v "$(pwd)/images:/app/images" \
  "$IMAGE_NAME" \
  ./replicator.sh -c config.yaml
