ARG BASE_IMAGE=registry.suse.com/bci/bci-base:16.1
FROM ${BASE_IMAGE}

# Install necessary tools: findutils (for xargs), curl (for downloading regctl), awk, grep
RUN zypper -n in findutils curl awk grep tar gzip wget && \
    zypper clean -a

# Install regctl
ARG REGCTL_VERSION=v0.11.7
ENV REGCTL_VERSION=${REGCTL_VERSION}
RUN ARCH=$(uname -m) && \
    if [ "$ARCH" = "x86_64" ]; then REGCTL_ARCH="amd64"; \
    elif [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then REGCTL_ARCH="arm64"; \
    else echo "Unsupported architecture: $ARCH" && exit 1; fi && \
    curl -L "https://github.com/regclient/regclient/releases/download/${REGCTL_VERSION}/regctl-linux-${REGCTL_ARCH}" > /usr/local/bin/regctl && \
    chmod 755 /usr/local/bin/regctl

# Install Helm
ARG HELM_VERSION=v4.3.2
ENV HELM_VERSION=${HELM_VERSION}
RUN ARCH=$(uname -m) && \
    if [ "$ARCH" = "x86_64" ]; then HELM_ARCH="amd64"; \
    elif [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then HELM_ARCH="arm64"; \
    else echo "Unsupported architecture: $ARCH" && exit 1; fi && \
    curl -L "https://get.helm.sh/helm-${HELM_VERSION}-linux-${HELM_ARCH}.tar.gz" | tar -xz -C /tmp && \
    mv /tmp/linux-${HELM_ARCH}/helm /usr/local/bin/helm && \
    chmod 755 /usr/local/bin/helm && \
    rm -rf /tmp/linux-${HELM_ARCH}

# Set up app directory
WORKDIR /app

# Copy scripts into the container
COPY replicator.sh staging.sh fetch-image.txt.sh replicate-helm.sh /app/

# Make them executable
RUN chmod +x /app/*.sh

# Optional: You can copy config if you want it baked in,
# but it's typically better to mount it via -v $(pwd)/config.yaml:/app/config.yaml:ro
# Also mount the images directory via -v $(pwd)/images:/app/images

# We use replicator.sh as the default command, but it can be overridden
CMD ["./replicator.sh", "-c", "config.yaml"]
