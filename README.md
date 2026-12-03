# OCI Artifact Replicator

This project provides an automated, containerized solution to replicate, synchronize, and stage OCI artifacts/images between container registries. It achieves high throughput by comparing source lists with target registries and running concurrent copying tasks using `regctl`.

## Architecture Overview

The toolset includes:
1. **`fetch-image.txt.sh`**: Downloads lists of required images for K3s, RKE2, Rancher, and Harvester. Supports standard community releases as well as Rancher Prime / Harvester Prime channels (with automatic registry rewriting and companion system-agent installer / upgrade image injection).
2. **`replicate-helm.sh`**: Pulls Helm charts from external HTTPS and OCI repositories, pushes the chart `.tgz` archives directly to `oci://<target-registry>/helm`, and automatically extracts referenced container image dependencies into `images/<chart>-<version>-images.txt` for replication.
3. **`replicator.sh`**: Scans the `images/` directory, checks which tags already exist on the target registry to avoid redundant transfers, and replicates missing images concurrently with `regctl`.
4. **`staging.sh`**: Promotes artifacts across deployment tiers within the target registry (e.g., root -> `rke-test` -> `rke-int` -> `rke-prod`), leveraging concurrent repository and tag discovery.
5. **Replicator UI**: A web-based companion (`5-run-ui.sh`) that wraps the underlying scripts, providing a visual way to manage configuration, execute replication workflows, and monitor progress.

All container synchronization uses the standalone `regctl` CLI to stream layers directly between registries without requiring a local Docker or Podman daemon during runtime. Podman convenience wrappers are provided for execution.

---

## Configuration (`config.yaml`)

> **Network Requirements**: The execution environment (whether running scripts directly on the host, inside Podman containers, or via GitLab Runners) must have network access to both the external source registries and repositories (e.g., Docker Hub, GitHub, Quay, `dp.apps.rancher.io`, and external Helm repositories) as well as the internal target registry.

> **Proxy Configuration**: In environments utilizing an outbound HTTP/HTTPS proxy, the host system must be configured with standard proxy variables (`HTTP_PROXY`, `HTTPS_PROXY`, and `NO_PROXY`). Ensure the internal target registry hostname/IP is explicitly listed in `NO_PROXY` so traffic to the destination registry bypasses the proxy. For container-based scenarios (e.g., Podman convenience scripts or GitLab Runner pods), proxy environment variables must be injected into the running containers (e.g., passing `-e HTTP_PROXY -e HTTPS_PROXY -e NO_PROXY` to `podman run` or configuring runner environment settings).

All scripts read settings from `config.yaml`. Copy `config.yaml.example` to `config.yaml` to configure your environment:

```yaml
target_registry: "registry01.local"

# Container image build settings (used by 0-build.sh)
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

## Target Registry Prerequisites

Depending on your target registry platform (such as Harbor, Quay, or GitLab Container Registry), projects or top-level namespaces often do not auto-create and must be created before running replication:

- **`helm`**: Required by `replicate-helm.sh` to store OCI Helm chart artifacts (`oci://<target-registry>/helm`).
- **Source Registry FQDNs**: Required by `replicator.sh` to mirror source repositories under their source registry names (e.g., `docker.io`, `registry.suse.com`, `registry.rancher.com`, `quay.io`, `dp.apps.rancher.io`).
- **Stage Namespaces**: Required by `staging.sh` for each stage defined in `config.yaml` (e.g., `rke-test`, `rke-int`, `rke-prod`).

Ensure the service account user configured in `config.yaml` has push/write permissions on each of these projects/namespaces.

---

## Getting Started

### 0. Install Host Tools (`install-tools.sh`)

If executing scripts directly on the host rather than inside containers, install the required `regctl` and `helm` binaries using `install-tools.sh`. The script detects the operating system (`linux`/`darwin`) and CPU architecture (`amd64`/`arm64`), reads pinned versions from `config.yaml`, and installs them:

```bash
# Install to /usr/local/bin (uses sudo if needed)
sudo ./install-tools.sh

# Specify custom directory or version overrides
./install-tools.sh -d ~/.local/bin -r v0.11.7 -m v4.3.2
```

### 1. Build the Container

We use a SUSE BCI-based image that bundles all dependencies along with the latest `regctl` statically. Use the provided build script:

```bash
./0-build.sh
```

### 2. Fetch the Image Lists

Fetch the starting text lists. By default, these lists are saved to the `images/` directory.

We provide a convenience wrapper script:

```bash
./1-run-fetch.sh
```

*(This automatically mounts the local directories and SSL certificates into the podman container and runs `fetch-image.txt.sh`)*

### 3. Replicate Helm Charts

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
./3-run-helm-replicate.sh
```

### 4. Run Replicator

The replicator runs through any `.txt` lists found inside the `images/` directory, checks what tags are currently missing on the remote `target_registry`, and then replicates them using parallel jobs.

Use the wrapper script:

```bash
./4-run-replicate.sh
```

Logs will be generated both locally on your screen and saved internally. If you need to redirect logs, you can do so normally (e.g., `./run-replicate.sh > out.log`).

#### Custom / Manually Created Image Lists

In addition to automatically fetched lists and Helm-derived image lists, you can manage custom image lists in your Git repository by adding `.txt` files directly inside the `images/` directory (for example, `images/other-images.txt`).

Each file contains one image reference per line (empty lines and lines starting with `#` are ignored):

```text
docker.io/library/redis:7.2.4
quay.io/argoproj/argocd:v2.10.4
registry.k8s.io/ingress-nginx/controller:v1.10.0
```

*(Note: Since `images/` is ignored by default in `.gitignore`, use `git add -f images/other-images.txt` to track manual lists in Git).*

Any `.txt` file placed in `images/` is automatically:
- Replicated into `<target_registry>/<source-registry>/...` during `replicator.sh`
- Scanned by `staging.sh` to identify source registries and promoted across stages (`rke-test` -> `rke-int` -> `rke-prod`)
- Included in the generated `registries.yaml.example` mirror mappings for RKE2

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

### 6. Replicator UI (Web Interface)

The toolset includes a lightweight, web-based companion UI that wraps the underlying configuration and execution scripts.

To start the UI locally (requires Python 3):

```bash
./5-run-ui.sh
```

Then navigate to `http://localhost:5000` in your browser.

#### UI Previews

**Configuration Tab**
Provides a form-based and raw YAML editor for your `config.yaml` settings.

```text
======================================================================
                      OCI Artifact Replicator UI
======================================================================
 [ Configuration ]   Charts     Runner & Logs 
----------------------------------------------------------------------
 config.yaml                             [ Toggle Raw Editor ] [ Save ]
 
 Target Registry 
 [ registry01.local                                                  ]
 
 Flags
 [x] Prime   [ ] Harvester Prime
 
 Parallel Jobs (Replication)       Parallel Tag Jobs (Staging)
 [ 4 ]                             [ 8 ]

 Versions to Fetch
 RKE2:        [ v1.32.2+rke2r1                                       ]
 K3s:         [ v1.32.2+k3s1                                         ]
 Rancher:     [ v2.10.2                                              ]
 Harvester:   [ v1.4.0                                               ]
======================================================================
```

**Runner & Logs Tab**
Execute the shell scripts directly from the browser and monitor real-time output.

```text
======================================================================
                      OCI Artifact Replicator UI
======================================================================
  Configuration      Charts    [ Runner & Logs ]
----------------------------------------------------------------------
 [ Run Fetch ]  [ Run Helm ]  [ Run Replicator ]  | [ rke-test v] [ Run Stage ]
 
 Logs Viewer                              [x] Auto Refresh [ Refresh ] [ Clear ]
 .---------------------------------------------------------------------------.
 | [INFO] Starting replicator workflow...                                    |
 | [INFO] Processing list: images/rancher-images.txt                         |
 | [INFO] Fetching manifest for docker.io/rancher/rancher:v2.10.2            |
 | [INFO] Copying to registry01.local/docker.io/rancher/rancher:v2.10.2      |
 | [SUCCESS] Copied 125 MB in 4.2s                                           |
 '---------------------------------------------------------------------------'
======================================================================
```
