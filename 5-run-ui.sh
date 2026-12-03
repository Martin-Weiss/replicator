#!/usr/bin/env bash

# 5-run-ui.sh
# Convenience wrapper to build and run the replicator web UI using Podman.

set -euo pipefail

if [[ ! -f "config.yaml" ]]; then
    echo "ERROR: config.yaml not found in the current directory."
    echo "Please copy config.yaml.example to config.yaml and configure it."
    exit 1
fi

IMAGE_NAME=$(grep "^image_name:" "config.yaml" | sed -E 's/^image_name:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true

if [[ -z "$IMAGE_NAME" ]]; then
    echo "ERROR: 'image_name' not found in config.yaml. Please define it to match the image built by 0-build.sh."
    exit 1
fi

UI_IMAGE_NAME="${IMAGE_NAME}-ui"

echo "Ensuring base image $IMAGE_NAME exists..."
if ! podman image exists "$IMAGE_NAME"; then
    echo "Base image $IMAGE_NAME not found. Please run ./0-build.sh first."
    exit 1
fi

echo "Building UI container image ($UI_IMAGE_NAME)..."
podman build \
  --build-arg "BASE_IMAGE=$IMAGE_NAME" \
  -t "$UI_IMAGE_NAME" -f ui/Dockerfile .

echo "Running Replicator UI on http://localhost:5000..."
echo "Default login: admin / admin"
echo "To stop the UI, run: podman stop replicator-ui"

# Stop and remove any existing container with the same name
podman rm -f replicator-ui 2>/dev/null || true

podman run -d --rm --name replicator-ui \
  -p 5000:5000 \
  -e DATA_DIR=/app \
  -e EXEC_DIR=/app \
  -v /etc/ssl/ca-bundle.pem:/etc/ssl/ca-bundle.pem:ro \
  -v "$(pwd):/app" \
  "$UI_IMAGE_NAME"