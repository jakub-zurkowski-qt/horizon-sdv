<!-- Copyright (c) 2026 The Qt Company Ltd., All Rights Reserved.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

        http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License. -->

# Squish Cloud Workstation Module

Helm chart path: `gitops/modules/squish-workstation`

Self-service [Google Cloud Workstations](https://cloud.google.com/workstations/docs/overview) with
[Squish](https://www.qt.io/quality-assurance/squish), the GUI test automation tool from The Qt Company,
preinstalled on the Horizon Desktop (XFCE, browser access through Selkies). The Artifact Registry repository,
workstation VM service account, cluster, and configuration are provisioned declaratively with Kubernetes Config
Connector (KCC) when the module is enabled in the Developer Portal. **No Terraform change is required**: IAM
bindings are pre-provisioned by an administrator (see [Prerequisites](#prerequisites)) unless KCC IAM management
is explicitly opted in.

The module is supported in the main environment only; rendering fails when `config.isSubEnvironment` is true
because its GCP resource IDs (cluster, configuration, VM service account, image repository) are project-global.

## Table of contents

- [Components](#components)
- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Enabling the Module](#enabling-the-module)
- [Building the Squish Image](#building-the-squish-image)
- [Creating a Workstation](#creating-a-workstation)
- [Smoke Test](#smoke-test)
- [Configuration](#configuration)
- [Security Model](#security-model)
- [Troubleshooting](#troubleshooting)
- [Disabling the Module](#disabling-the-module)
- [Licensing](#licensing)

## Components

| Component | Name | Path |
| :--- | :--- | :--- |
| Child Application (KCC) | `mod-squish-workstation-squish-workstation-app` | `squish-workstation-app/` |
| Child Application (pipelines) | `mod-squish-workstation-argo-workflows` | `argo-workflows/` |
| Developer Portal overview | `mod-squish-workstation-overview` | `portal/overview.html` |
| Image build context | `squish` image | `image/` |

Config Connector resources (namespace `squish-workstation-app`, created and owned by the KCC child Application; it
holds no pods), in Argo CD sync-wave order. Every resource except the `squish.creators` bindings carries
`cnrm.cloud.google.com/deletion-policy: <squish.deletionPolicy>`. The overview Deployment and Service run in the
`module-manager` namespace.

| Wave | Kind | Purpose |
| :--- | :--- | :--- |
| 1 | `ArtifactRegistryRepository` `squish-workstation` | Docker repository for the Squish image. |
| 1 | `IAMServiceAccount` `squish-workstation-vm` | Service account of the workstation VMs. |
| 2 | `IAMPolicyMember` (resource level, opt-in) | Only with `squish.kcc.resourceIamBindings.enabled: true`. VM SA: `secretmanager.secretAccessor` on the Qt Account secret, `artifactregistry.reader` on the `squish-workstation` repository. |
| 2 | `IAMPolicyMember` (project level, opt-in) | Only with `squish.kcc.projectIamBindings.enabled: true`. VM SA: `logging.logWriter`. Each entry of `squish.creators`: `workstations.workstationCreator` and `workstations.operationViewer`. |
| 3 | `WorkstationCluster` `squish-workstation-cluster` | Only with `squish.createCluster: true` (default). Cluster on the platform VPC (`sdv-network` / `sdv-subnet`). |
| 4 | `WorkstationConfig` `squish-workstation-config` | Machine type, pool size, persistent home disk, Squish image. |

Argo Workflows (namespace `{namespacePrefix}workflows`, exposed in the Developer Portal and Horizon CLI):

| WorkflowTemplate | Sensor | Purpose |
| :--- | :--- | :--- |
| `squish-workstation-init` | `webhook-squish-workstation-init` | Checks prerequisites, then builds and pushes the Squish image with `common-docker-image-build`. |
| `squish-workstation-execute` | `webhook-squish-workstation-execute` | Smoke test (`admin` role): starts a `squish-smoke-*` test workstation and verifies the Squish installation and Qt Account login. |

**Hard dependency:** `workloads-common` (provides the `common-docker-image-build` and
`prepare-pipeline-git-creds` ClusterWorkflowTemplates). It is enabled automatically.

There is no Gateway HTTPRoute: workstations are opened through their Cloud Workstations URL.

## Architecture

```text
horizon-preflight  →  horizon-desktop  →  squish            (image layers, Artifact Registry)
                       (Jenkins jobs)      (squish-workstation-init)

Module Manager → mod-squish-workstation
                 ├── mod-squish-workstation-squish-workstation-app  → KCC → GCP (AR, IAM, cluster, config)
                 ├── mod-squish-workstation-argo-workflows          → WorkflowTemplates + Sensors
                 └── mod-squish-workstation-overview                → Developer Portal overview
```

The Squish layer (`image/`) follows the Horizon Desktop hook model
(see [Workstation Images](../../../docs/workloads/cloud-workstations/workstation_images.md)):

- `post-install-hooks.d/01_install_squish.sh` (image build): downloads the Squish installer (`https://` with
  curl, `gs://` with gcloud), verifies its SHA-256 checksum, reads the Qt Account from Secret Manager and runs the
  unattended install (`license-qt-account=1 telemetry=0`, credentials in `QT_ACCOUNT_LOGIN_EMAIL` /
  `QT_ACCOUNT_LOGIN_PASSWORD`, never on the command line) into `/opt/qt/squish` from a private temporary directory
  (with a temporary `HOME`). The installer output is filtered so that the e-mail address and password are shown as
  `***`. On exit the hook stops the Qt License Service daemon (`qtlicd`) the installer started and removes the
  temporary directory, so neither the credentials nor the build user's Qt License Service login end up in the image
  layer. Only the secret *name* is stored in the image (`/opt/qt/.squish-gcp-qt-account-secret`).
- `Dockerfile`: `configure_workstation.sh` only logs a warning when a hook fails, so the build asserts afterwards
  that `/opt/qt/squish/bin` and the secret reference exist and that no `/root/.squish-license`, `/root/.squish`,
  `/root/.local/share/Qt` or running `qtlicd` is left. Build settings (`GCP_PROJECT`, `SQUISH_*`, `EXTRA_PKGS`,
  `CURL_OPTS`) are build arguments only and are not exported into the runtime image.
- `etc/workstation-startup.d/200_setting-squish.sh` (each workstation start, before systemd): links `~/squish` to
  `/opt/qt/squish`. It runs while the base image's boot firewall (`traffic_control.sh block`) still drops all
  non-loopback input, so it does nothing that needs the network.
- `etc/systemd/system/squish-license.service` → `/usr/local/sbin/fetch-squish-license.sh` (each workstation start,
  after `permit-traffic.service` and `user-setup.service`): reads the Qt Account from Secret Manager (project from
  `GOOGLE_CLOUD_PROJECT` or the metadata server, with retries) and runs
  `squishconfig --license-qt-account --login --disable-telemetry` as the workstation user. That configures the
  user's Qt License Service (`~/.local/share/Qt/qtlicd`) and writes `~/.squish-license`. The credentials reach
  `squishconfig` on stdin and then only its environment, never a command line, and are masked in its output.
  Qt Account licensing needs internet access from the workstation (Horizon's Cloud NAT on `sdv-network`).

## Prerequisites

1. **Qt Account in Secret Manager.** Squish (9.3 or later) is licensed through a Qt Account that holds a Squish
   license (request one, or a free trial, from The Qt Group on the
   [Squish product page](https://www.qt.io/quality-assurance/squish)). Store the account's e-mail address and
   password as JSON in the platform project. The default secret name is `squish-qt-account`
   (`squish.qtAccountSecretName`):

   ```bash
   read -r -p 'Qt Account e-mail: ' QT_EMAIL; read -r -s -p 'Password: ' QT_PASSWORD; echo
   jq -n --arg email "${QT_EMAIL}" --arg password "${QT_PASSWORD}" '{email: $email, password: $password}' | \
     gcloud secrets create squish-qt-account \
       --project="${PROJECT_ID}" --replication-policy=automatic --data-file=-
   unset QT_PASSWORD
   ```

   Use a dedicated account for the platform that holds only the Squish license: every workstation user is logged in
   with it and, with `sudo` and the VM service account, can read the password (see [Security Model](#security-model)).
   Never commit credentials to the repository. The `workflow-executor`
   service account (image build) already has project-level Secret Manager access; the workstation VM service
   account needs `roles/secretmanager.secretAccessor` on this secret only (step 4).

   To change the password, add a new secret version. Workstations use it at their next start; the image does not
   need to be rebuilt.

2. **Internet access from the workstations.** Qt Account licensing contacts The Qt Company's license service at
   every workstation start. Workstation VMs have no external IP addresses (`workstation.disablePublicIPAddresses`),
   so they reach the internet through the platform's Cloud NAT on `sdv-network`, which Horizon creates by default.

3. **Horizon Desktop base image.** The Squish image is layered on
   `<region>-docker.pkg.dev/<project>/horizon-sdv/cloud-ws-images/horizon-desktop:latest`. Publish it with the
   Jenkins job *Cloud Workstations > Workstation Images > Horizon Desktop* (or *Workstation Image Chain*), or
   pass another image as the `baseImage` workflow parameter.

4. **IAM bindings (administrator).** By default the module creates no IAM bindings: Horizon's cluster-mode
   Config Connector service account `gke-config-connector-sa` (`roles/editor`) has no `*.setIamPolicy`
   permission, and granting it IAM administration would let any chart create arbitrary bindings. An administrator
   pre-provisions them once, after enabling the module (wave 1 creates the VM service account and the repository):

   | Member | Role | Resource |
   | :--- | :--- | :--- |
   | `serviceAccount:squish-workstation-vm@<project>.iam.gserviceaccount.com` | `roles/secretmanager.secretAccessor` | secret `squish-qt-account` |
   | `serviceAccount:squish-workstation-vm@<project>.iam.gserviceaccount.com` | `roles/artifactregistry.reader` | repository `squish-workstation` |
   | `serviceAccount:squish-workstation-vm@<project>.iam.gserviceaccount.com` | `roles/logging.logWriter` | project |
   | each workstation creator (user or group) | `roles/workstations.workstationCreator` | project |
   | each workstation creator (user or group) | `roles/workstations.operationViewer` | project |

   ```bash
   VM_SA="serviceAccount:squish-workstation-vm@${PROJECT_ID}.iam.gserviceaccount.com"
   gcloud secrets add-iam-policy-binding squish-qt-account \
     --project="${PROJECT_ID}" --member="${VM_SA}" --role=roles/secretmanager.secretAccessor
   gcloud artifacts repositories add-iam-policy-binding squish-workstation \
     --project="${PROJECT_ID}" --location="${REGION}" --member="${VM_SA}" --role=roles/artifactregistry.reader
   gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="${VM_SA}" --role=roles/logging.logWriter
   for role in roles/workstations.workstationCreator roles/workstations.operationViewer; do
     gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="group:qa-team@example.com" --role="${role}"
   done
   ```

   Without the secret binding the workstation starts but Squish is not licensed (no `~/.squish-license`); without
   the repository binding it cannot pull the Squish image; without `roles/logging.logWriter` it does not ship its
   logs to Cloud Logging.

   To let Config Connector manage the bindings instead, opt in explicitly:
   - `squish.kcc.resourceIamBindings.enabled: true` (secret and repository bindings) requires that
     `gke-config-connector-sa` holds `roles/secretmanager.admin` on the secret and `roles/artifactregistry.admin`
     on the repository (on those single resources, not on the project).
   - `squish.kcc.projectIamBindings.enabled: true` (`logging.logWriter`, `squish.creators`) requires
     `resourcemanager.projects.setIamPolicy`; enable it only if your environment deliberately allows Config
     Connector to manage project IAM. `squish.creators` is then reconciled by the module.

## Enabling the Module

1. Open the Developer Portal → **Administration** → **Modules**.
2. Enable **squish-workstation** (`workloads-common` is enabled automatically).
3. Wait for the Argo CD applications and KCC resources to become ready. Creating the workstation cluster
   takes about 20 minutes (skipped with `squish.createCluster: false`):

   ```bash
   kubectl get applications -n argocd | grep mod-squish-workstation
   kubectl get artifactregistryrepositories,iamserviceaccounts,iampolicymembers,workstationclusters,workstationconfigs \
     -n squish-workstation-app
   ```

## Building the Squish Image

Submit `squish-workstation-init` from the Developer Portal (module tab → **Workflow Templates**) or with the
Horizon CLI:

```bash
horizon workflow submit --module squish-workstation --template squish-workstation-init --output json
```

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `baseImage` | `<region>-docker.pkg.dev/<project>/horizon-sdv/cloud-ws-images/horizon-desktop:latest` | Base image for the Squish layer. Must be an Artifact Registry image in the platform project with a tag or `@sha256:` digest; anything else is rejected. |
| `imageTag` | `latest` | Tag to push (`[A-Za-z0-9_][A-Za-z0-9._-]{0,127}`). The WorkstationConfig uses `squish.imageTag`. |
| `dryRun` | `false` | Build without pushing. |
| `installerUrl` | `squish.build.installerUrl` (empty) | Squish installer to use instead of the release pinned in `image/Dockerfile`: `https://<host>/<path>` or `gs://<bucket>/<object>`. Requires `installerSha256`. |
| `installerSha256` | `squish.build.installerSha256` (empty) | SHA-256 of that installer (64 lowercase hex characters). |

The image contains Squish for Android: `image/Dockerfile` pins the 9.3.1 release (`SQUISH_DOWNLOAD_URL`,
`SQUISH_SHA256`). Qt Account licensing needs Squish 9.3 or later, so `installerUrl` must not point to an older
package. Re-run the workflow to update Squish (change both values in `image/Dockerfile`) or to pick up a new base
image. Running workstations use the new image after their next start.

To build with a package that is not published yet, upload it to a private bucket in the platform project and
pass its `gs://` URL and checksum (as workflow parameters, or as `squish.build.installerUrl` /
`squish.build.installerSha256`). The build's service account needs read access to the bucket:

```bash
gcloud storage buckets create "gs://${PROJECT_ID}-squish-installers" --project="${PROJECT_ID}" \
  --location="${REGION}" --uniform-bucket-level-access
gcloud storage cp squish-9.3.1-android-linux-x86_64.run "gs://${PROJECT_ID}-squish-installers/"
gcloud storage buckets add-iam-policy-binding "gs://${PROJECT_ID}-squish-installers" \
  --member="serviceAccount:gke-argo-workflows-sa@${PROJECT_ID}.iam.gserviceaccount.com" \
  --role=roles/storage.objectViewer
sha256sum squish-9.3.1-android-linux-x86_64.run
```

## Creating a Workstation

Users listed in `squish.creators` (or granted the creator roles by an administrator, see
[Prerequisites](#prerequisites)) can create their own workstation:

1. Open **Cloud Workstations** → **Workstations** in the Google Cloud console and click **Create workstation**.
2. Select the configuration **Squish** (`squish-workstation-config`), then **Start** and **Launch**.

Or with gcloud (use the existing cluster's name with `squish.createCluster: false`):

```bash
gcloud workstations create my-squish \
  --config=squish-workstation-config --cluster=squish-workstation-cluster --region="${REGION}"
gcloud workstations start my-squish \
  --config=squish-workstation-config --cluster=squish-workstation-cluster --region="${REGION}"
```

Squish is installed in `/opt/qt/squish` (linked as `~/squish`). Start the Squish IDE from the desktop menu
(**Applications** → **Development**) or with `~/squish/squishide`. At every start, `squish-license.service` logs
the workstation user in with the platform's Qt Account (`~/.squish-license`, `~/.local/share/Qt/qtlicd`), so no
license dialog appears. See the [Squish documentation](https://doc.qt.io/squish/) to get started.

## Smoke Test

`squish-workstation-execute` creates the workstation `squish-smoke-test` (if missing), starts it and checks over
SSH that `~/squish` exists and that `squish-license.service` (the Qt Account login of this boot) succeeded; it fails
early when the unit has failed. It runs as `workflow-executor-elevated`
(`roles/workstations.admin`), so:

- Submitting it requires the `admin` role (`horizon-sdv.io/required-role: admin`, enforced by the Horizon API when
  role checks are on).
- `workstationId` must start with `squish-smoke-`, so the workflow can never stop or delete a user's workstation.
- The workstation is stopped (and deleted with `deleteWorkstation=true`) by the Argo `onExit` handler, which also
  runs when the workflow is aborted, times out (`activeDeadlineSeconds: 1800`) or its pod is evicted.

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `workstationId` | `squish-smoke-test` | Test workstation ID (`squish-smoke-[a-z0-9-]{0,49}[a-z0-9]`). |
| `verifySquish` | `true` | Check over SSH that Squish is installed and the Qt Account login succeeded. |
| `deleteWorkstation` | `false` | Delete the workstation afterwards. Its home disk is retained (`reclaimPolicy: RETAIN`) and must be deleted manually. |

## Configuration

Edit the `squish` block in [`values.yaml`](./values.yaml):

| Value | Default | Description |
| :--- | :--- | :--- |
| `region` | `config.region` | Region of the cluster, config and image repository. |
| `network` / `subnetwork` | `sdv-network` / `sdv-subnet` | Platform VPC (`config.network` / `config.subnetwork` take precedence if injected). |
| `qtAccountSecretName` | `squish-qt-account` | Secret Manager secret with the Qt Account (JSON `{"email": ..., "password": ...}`) that licenses Squish. |
| `build.baseImage` | `""` | Default `baseImage` of `squish-workstation-init` (empty: `horizon-desktop:latest` of the platform project). |
| `build.installerUrl` / `build.installerSha256` | `""` / `""` | Default `installerUrl` / `installerSha256` of `squish-workstation-init` (empty: the release pinned in `image/Dockerfile`). |
| `createCluster` | `true` | Create the dedicated `WorkstationCluster` `clusterName`. Set `false` to attach the configuration to `existingClusterExternal`. |
| `existingClusterExternal` | `""` | Existing cluster in the same region, `projects/<id>/locations/<region>/workstationClusters/<cluster>` (e.g. `sdv-cloud-ws-cluster`). Required when `createCluster` is `false`; the workflows then use its name. |
| `artifactRepository` | `squish-workstation` | Artifact Registry repository for the Squish image; the VM SA needs `artifactregistry.reader` on it. |
| `imageName` / `imageTag` | `squish` / `latest` | Image the WorkstationConfig runs (and `squish-workstation-init` pushes by default). |
| `creators` | `[]` | Principals allowed to create workstations, e.g. `group:qa@example.com`. Only applied when `kcc.projectIamBindings.enabled` is true. |
| `workstation.machineType` | `e2-standard-8` | Workstation machine type. |
| `workstation.poolSize` | `0` | Pre-started VMs for fast startup (billed while idle). |
| `workstation.bootDiskSizeGB` | `50` | Boot disk size. |
| `workstation.enableNestedVirtualization` | `false` | Needed to run the Android emulator on the workstation. Requires a machine type that supports nested virtualization (for example N2; E2 does not). |
| `workstation.disablePublicIPAddresses` | `true` | No external IPs on workstation VMs (`sdv-subnet` has Cloud NAT and Private Google Access). |
| `workstation.persistentDisk.sizeGB` | `500` | Home disk size. |
| `workstation.persistentDisk.diskType` | `pd-balanced` | Home disk type. |
| `workstation.idleTimeout` / `runningTimeout` | `1200s` / `43200s` | Automatic shutdown timers. |
| `deletionPolicy` | `abandon` | KCC deletion policy for the repository, VM service account and its bindings, cluster and config (see below). |
| `kcc.resourceIamBindings.enabled` | `false` | Let Config Connector create the VM bindings on the Qt Account secret and the repository. See [Prerequisites](#prerequisites). |
| `kcc.projectIamBindings.enabled` | `false` | Let Config Connector create the project-level bindings (`logging.logWriter`, `creators`). See [Prerequisites](#prerequisites). |

The `creators` grants are project-wide because Config Connector cannot bind IAM on `WorkstationConfig`
resources; creators can therefore create workstations from any configuration in the project.

## Security Model

- **No IAM administration by Config Connector by default.** Config Connector runs in cluster mode, so granting
  its service account IAM administration would let any chart grant arbitrary roles. All IAM bindings are
  therefore opt-in (`squish.kcc.resourceIamBindings.enabled`, `squish.kcc.projectIamBindings.enabled`, both
  `false`) and otherwise pre-provisioned by an administrator.
- **Least privilege for the workstation VM.** The VM service account is meant to read only the Qt Account secret and
  pull only from the `squish-workstation` repository (resource-level bindings). Workstation VMs have no external
  IP addresses by default.
- **No credentials in the image or the logs.** The Qt Account is read at build time into a private temporary
  directory that is removed on exit (together with the build user's Qt License Service login), and the build fails
  if license files or a `qtlicd` daemon remain. The installer output is masked. At runtime a systemd unit logs the
  workstation user in with the same account, without exposing the credentials on a command line or in the journal.
  Anyone who can read the secret (the workstation VM service account, project Secret Manager readers) can use the
  account. **This includes every workstation user**: the user has passwordless `sudo` and the VM service account's
  token from the metadata server, so they can read the secret (and the account e-mail is in
  `~/.local/share/Qt/qtlicd/logs/qtlicd.log`). Use a dedicated Qt Account that holds only the Squish license, never
  a personal account, and rotate its password when users leave (see Prerequisites).
- **Validated workflow input.** `squish-workstation-init` accepts only base images from the platform project's
  Artifact Registry, validates `imageTag`, and accepts `installerUrl` only as a well-formed `https://` or `gs://`
  URL together with a SHA-256 before anything is passed to the BuildKit build; the installer is always
  checksum-verified;
  `squish-workstation-execute` accepts only `squish-smoke-*` workstation IDs.
- **Elevated smoke test for admins only.** `squish-workstation-execute` runs as `workflow-executor-elevated` and
  requires the `admin` role; its `onExit` handler always stops the test workstation, and both workflows have
  `activeDeadlineSeconds` and container resource limits.
- **Explicit workflow service accounts.** The Sensors set `serviceAccountName` on submitted Workflows
  (`workflow-executor` for init, `workflow-executor-elevated` for execute), so the controller default cannot
  replace them.
- **Pruning.** Both child Applications use `automated.prune: true`, so removing an entry from `creators`
  removes its binding.

## Troubleshooting

| Symptom | Check / fix |
| :--- | :--- |
| `squish-workstation-init` fails in `check-prerequisites` | The step prints the reason: unreadable or malformed Qt Account secret, missing repository, base image not found (publish *Horizon Desktop* or pass `baseImage`), unreadable `gs://` installer (grant `roles/storage.objectViewer` on the bucket). |
| Build fails with `sha256sum: ... did NOT match` | `installerSha256` (or `SQUISH_SHA256`) does not belong to the downloaded package. |
| Squish asks for a license on the workstation | On the workstation: `systemctl status squish-license.service` and `journalctl -u squish-license.service`. Usual causes: missing secret binding for the VM service account (Prerequisites step 4), no internet access (Cloud NAT), or a wrong password in the secret. Restart the service with `sudo systemctl restart squish-license.service` after fixing it. |
| Workstation does not start or cannot pull the image | `roles/artifactregistry.reader` for the VM service account on `squish-workstation`, and that `squish-workstation-init` has pushed `squish:<squish.imageTag>`. |

## Disabling the Module

With the default `deletionPolicy: abandon`, disabling the module removes the Kubernetes resources but keeps the
workstation cluster, configuration, users' workstations and home disks, and the image repository in GCP, so no
data is lost and re-enabling adopts them again. The VM service account and its bindings are kept as well, so
abandoned workstations keep working; `creators` bindings are always deleted. Bindings pre-provisioned by an
administrator are not touched. To remove everything, delete the workstations, the configuration and the cluster
with `gcloud workstations`, then the Artifact Registry repository `squish-workstation`, the service account
`squish-workstation-vm` and the administrator-provisioned bindings.

## Licensing

The module (charts, manifests, scripts and documentation) is licensed under the Apache License 2.0.
**Squish is proprietary software of The Qt Company** and requires a valid license. It is not part of this
repository: the installer is downloaded at image build time (from The Qt Company, or from the operator's private
bucket with `installerUrl`), so nothing is placed in `third_party/`.
