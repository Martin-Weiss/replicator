#!/usr/bin/env bash

# install-tools.sh
# Fetch and install required binaries (regctl and helm) to /usr/local/bin

set -euo pipefail

DEST_DIR="/usr/local/bin"
CONFIG_FILE="config.yaml"

REGCTL_VERSION=""
HELM_VERSION=""

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Fetch and install regctl and helm binaries to a target directory.

Options:
  -d <dir>      Installation directory (default: /usr/local/bin)
  -c <file>     Path to config.yaml to extract versions from (default: config.yaml)
  -r <version>  Override regctl version (default: from config.yaml or v0.11.7)
  -m <version>  Override helm version (default: from config.yaml or v4.3.2)
  -h            Show this help message

Example:
  sudo $0
  $0 -d /usr/local/bin -r v0.11.7 -m v4.3.2
EOF
    exit 1
}

while getopts "d:c:r:m:h" opt; do
    case ${opt} in
        d ) DEST_DIR=$OPTARG ;;
        c ) CONFIG_FILE=$OPTARG ;;
        r ) REGCTL_VERSION=$OPTARG ;;
        m ) HELM_VERSION=$OPTARG ;;
        h ) usage ;;
        * ) usage ;;
    esac
done
shift $((OPTIND -1))

# Extract versions from config.yaml if not overridden via flags
if [[ -f "$CONFIG_FILE" ]]; then
    [[ -z "$REGCTL_VERSION" ]] && REGCTL_VERSION=$(grep "^regctl_version:" "$CONFIG_FILE" | sed -E 's/^regctl_version:[ \t]*"?(.*)"?/\1/' | tr -d '"'\' || true)
    [[ -z "$HELM_VERSION" ]] && HELM_VERSION=$(grep "^helm_version:" "$CONFIG_FILE" | sed -E 's/^helm_version:[ \t]*"?(.*)"?/\1/' | tr -d '"'\' || true)
fi

# Fallback defaults
REGCTL_VERSION=${REGCTL_VERSION:-"v0.11.7"}
HELM_VERSION=${HELM_VERSION:-"v4.3.2"}

# Ensure versions have a 'v' prefix
[[ "$REGCTL_VERSION" != v* ]] && REGCTL_VERSION="v${REGCTL_VERSION}"
[[ "$HELM_VERSION" != v* ]] && HELM_VERSION="v${HELM_VERSION}"

# Architecture detection
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)

case "$ARCH" in
    x86_64)           BIN_ARCH="amd64" ;;
    aarch64|arm64)    BIN_ARCH="arm64" ;;
    *)
        echo "ERROR: Unsupported architecture: $ARCH" >&2
        exit 1
        ;;
esac

case "$OS" in
    linux|darwin) ;;
    *)
        echo "ERROR: Unsupported operating system: $OS" >&2
        exit 1
        ;;
esac

# Determine if sudo is required for DEST_DIR
SUDO=""
if [[ ! -w "$DEST_DIR" ]]; then
    if [[ $EUID -ne 0 ]]; then
        if command -v sudo &>/dev/null; then
            echo "Notice: Writing to $DEST_DIR requires root privileges. Using sudo."
            SUDO="sudo"
        else
            echo "ERROR: Destination $DEST_DIR is not writable and sudo is unavailable. Run as root." >&2
            exit 1
        fi
    fi
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Installing binaries for ${OS}/${BIN_ARCH} into ${DEST_DIR}..."

# 1. Install regctl
echo "-> Downloading regctl (${REGCTL_VERSION})..."
REGCTL_URL="https://github.com/regclient/regclient/releases/download/${REGCTL_VERSION}/regctl-${OS}-${BIN_ARCH}"
curl -fsSL "$REGCTL_URL" -o "$TMP_DIR/regctl"
$SUDO install -m 0755 "$TMP_DIR/regctl" "$DEST_DIR/regctl"
echo "   Installed regctl to $DEST_DIR/regctl"

# 2. Install Helm
echo "-> Downloading Helm (${HELM_VERSION})..."
HELM_URL="https://get.helm.sh/helm-${HELM_VERSION}-${OS}-${BIN_ARCH}.tar.gz"
curl -fsSL "$HELM_URL" | tar -xz -C "$TMP_DIR"
$SUDO install -m 0755 "$TMP_DIR/${OS}-${BIN_ARCH}/helm" "$DEST_DIR/helm"
echo "   Installed helm to $DEST_DIR/helm"

echo ""
echo "Verifying installed versions:"
"$DEST_DIR/regctl" version
"$DEST_DIR/helm" version --short
echo ""
echo "Installation completed successfully."