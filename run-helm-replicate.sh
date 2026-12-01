#!/usr/bin/env bash

# run-helm-replicate.sh
# Convenience wrapper to run the replicate-helm.sh script inside the replicator container.

set -euo pipefail

CONFIG_FILE="config.yaml"
CHARTS_FILE="charts.yaml"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: $CONFIG_FILE not found in the current directory."
    exit 1
fi

if [[ ! -f "$CHARTS_FILE" ]]; then
    echo "ERROR: $CHARTS_FILE not found in the current directory."
    echo "Please create a charts.yaml (see charts.yaml.example)."
    exit 1
fi

IMAGE_NAME=$(grep "^image_name:" "$CONFIG_FILE" | sed -E 's/^image_name:[ \t]*"?(.*)"?/\1/' | tr -d '"'\') || true
IMAGE_NAME=${IMAGE_NAME:-"replicator:latest"}

echo "Running replicate-helm.sh inside the $IMAGE_NAME container..."

podman run --rm -it \
  -v /etc/ssl/ca-bundle.pem:/etc/ssl/ca-bundle.pem:ro \
  -v "$(pwd)/config.yaml:/app/config.yaml:ro" \
  -v "$(pwd)/charts.yaml:/app/charts.yaml:ro" \
  -v "$(pwd)/images:/app/images" \
  "$IMAGE_NAME" \
  /app/replicate-helm.sh -c /app/config.yaml -f /app/charts.yaml
