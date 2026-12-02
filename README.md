# OCI Artifact Replicator

This project provides an automated, containerized solution to replicate, synchronize, and stage OCI artifacts/images between container registries. It achieves high throughput by comparing source lists with target registries and running concurrent copying tasks using `regctl`.

## Architecture Overview

The toolset includes:
1. **`fetch-image.txt.sh`**: Downloads lists of required images for K3s, RKE2, Rancher, and Harvester. Supports standard community releases as well as Rancher Prime / Harvester Prime channels (with automatic registry rewriting and companion system-agent installer / upgrade image injection).
2. **`replicate-helm.sh`**: Pulls Helm charts from external HTTPS and OCI repositories, pushes the chart `.tgz` archives directly to `oci://<target-registry>/helm`, and automatically extracts referenced container image dependencies into `images/<chart>-<version>-images.txt` for replication.
3. **`replicator.sh`**: Scans the `images/` directory, checks which tags already exist on the target registry to avoid redundant transfers, and replicates missing images concurrently with `regctl`.
4. **`staging.sh`**: Promotes artifacts across deployment tiers within the target registry (e.g., root -> `rke-test` -> `rke-int` -> `rke-prod`), leveraging concurrent repository and tag discovery.

All container synchronization uses the standalone `regctl` CLI to stream layers directly between registries without requiring a local Docker or Podman daemon during runtime. Podman convenience wrappers are provided for execution.

---

## Configuration (`config.yaml`)

All scripts read settings from `config.yaml`. Copy `config.yaml.example` to `config.yaml` to configure your environment:

```yaml
target_registry: "registry01.local"

# Container image build settings (used by build.sh)
image_name: "replicator:latest"
base_image: "registry.suse.com/bci/bci-base:16.1"
regctl_version: "v0.11.7"
helm_version: "v4.3.2"

# Concurrent worker count for image copying
parallel_jobs: 4

# Concurrent worker count for tag inspection (staging.sh)
parallel_tag_jobs: 8

# Stages for staging.sh (sequential promotion)
# - Stage 1 promotes from target_registry/<ext-reg>/... to target_registry/rke-test/<ext-reg>/...
# - Stage 2 promotes from rke-test to rke-int
# - Stage 3 promotes from rke-int to rke-prod
stages:
  - rke-test
  - rke-int
  - rke-prod

# Specific architectures to replicate (if omitted, all manifest architectures are copied)
architectures:
  - linux/amd64
  - linux/arm64

# Credentials for target and source registries
credentials:
  - registry: "registry01.local"
    username: "myuser"
    password: "mypassword"
  - registry: "quay.io"
    username: "stackstate+suse_internal"
    password: "..."

# Variables for 'fetch-image.txt.sh'
prime: true
harvesterprime: false
rke2_versions: "v1.32.2+rke2r1"
k3s_versions: "v1.32.2+k3s1"
rancher_versions: "v2.10.2"
harvester_versions: "v1.4.0"
```

---

## Getting Started

### 1. Build the Container

We use a SUSE BCI-based image that bundles all dependencies along with the latest `regctl` statically. Use the provided build script:

```bash
./build.sh
```

### 2. Fetch the Image Lists

Fetch the starting text lists. By default, these lists are saved to the `images/` directory.

We provide a convenience wrapper script:

```bash
./run-fetch.sh
```

*(This automatically mounts the local directories and SSL certificates into the podman container and runs `fetch-image.txt.sh`)*

### 3. Run Replicator

The replicator runs through any `.txt` lists found inside the `images/` directory, checks what tags are currently missing on the remote `target_registry`, and then replicates them using parallel jobs.

Use the wrapper script:

```bash
./run-replicate.sh
```

Logs will be generated both locally on your screen and saved internally. If you need to redirect logs, you can do so normally (e.g., `./run-replicate.sh > out.log`).

### 4. Replicate Helm Charts

The Helm replicator takes a list of charts configured in `charts.yaml`, downloads them (from either traditional HTTPS repos or OCI repos), and pushes the `.tgz` archives straight into your target registry under the `helm/` directory.

Copy `charts.yaml.example` to `charts.yaml` and configure it:
```yaml
charts:
  - name: rancher
    repo: https://releases.rancher.com/server-charts/latest
    version: 2.8.3
  - name: mariadb
    repo: oci://registry-1.docker.io/bitnamicharts
    version: 19.0.1
```

Run the Helm replication wrapper:
```bash
./run-helm-replicate.sh
```

### 5. Promotion / Staging

If you want to move images between environments inside the same server, use the staging wrapper script.
The staging workflow promotes replicated images sequentially across deployment tiers within the target registry without re-downloading from external sources.

If your config has:
#### Promotion Pipeline Progression

Given the following configuration in `config.yaml`:
```yaml
parallel_tag_jobs: 8
parallel_jobs: 4
stages:
  - rke-test
  - rke-int
  - rke-prod
```

You must explicitly ask the script to promote the images to a target stage.

**Promoting from root directly to `rke-test`:**
```bash
./run-stage.sh rke-test
```

**Promoting from `rke-test` to `rke-int`:**
```bash
./run-stage.sh rke-int
```

All targets verify existence before copying, ensuring high-speed incremental updates without wasting bandwidth.
