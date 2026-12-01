# OCI Artifact Replicator

This project provides an automated, containerized solution to replicate, synchronize, and stage OCI artifacts/images between container registries. It achieves high throughput by comparing source lists with target registries and running concurrent copying tasks using `regctl`.

## Architecture Overview

The toolset includes:
1. **`fetch-image.txt.sh`**: Scrapes and downloads lists of required images from common distribution sources (e.g., K3s, RKE2, Rancher).
2. **`replicator.sh`**: Synchronizes images from multiple source registries to your target registry based on the `.txt` lists.
3. **`replicate-helm.sh`**: Copies Helm charts from external HTTPS or OCI repositories and pushes them directly to `oci://<target-registry>/helm`.
4. **`staging.sh`**: Promotes artifacts from an initial registry location through multiple stages (e.g., `rke-test` -> `rke-int` -> `rke-prod`) based on your configuration.

All scripts use the standalone `regctl` tool to directly map and stream layers without depending on local Docker or Podman daemons during runtime. The entire environment is containerized for seamless execution.

---

## Configuration (`config.yaml`)

Both the replication and staging scripts depend on a central `config.yaml` file. Use the provided `config.yaml.example` as a template.

```yaml
target_registry: "registry01.local"

# Control how many images replicate at the exact same time
parallel_jobs: 4

# Stages for staging.sh (sequential promotion)
stages:
  - rke-test
  - rke-int
  - rke-prod

# Specific architectures to replicate (if omitted, all manifest architectures are copied)
architectures:
  - linux/amd64
  - linux/arm64

credentials:
  - registry: "registry01.local"
    username: "myuser"
    password: "mypassword"
  - registry: "quay.io"
    username: "stackstate+suse_internal"
    password: "..."

# Variables dedicated to 'fetch-image.txt.sh'
prime: true
rke2_versions: "v1.36.6+rke2r2"
k3s_versions: "v1.36.6+k3s1"
rancher_versions: "v2.15.4"
harvesterprime: false
harvester_versions: "v1.9.1"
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

If your config has:
```yaml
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
