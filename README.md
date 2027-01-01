# action-workflows

Reusable GitHub Actions workflows and composite actions for Flanksource projects. This repository also hosts the central Renovate control plane for the Flanksource GitHub organization.

## Central Renovate

Renovate discovers repositories through a GitHub App and creates version-update pull requests only for dependencies owned by Flanksource.

Consumer repositories do not need a `renovate.json` file. The global configuration disables onboarding and ignores repository-level Renovate configuration.

Dependabot remains responsible for security updates. Renovate's GitHub and OSV vulnerability-alert features are explicitly disabled here.

### How it works

The hourly workflow:

1. Exchanges the GitHub App ID and private key for a one-hour installation token covering every repository in the Flanksource organization installation.
2. Runs Renovate with [`renovate-config.js`](./renovate-config.js).
3. Discovers `flanksource/*` repositories accessible to the App.
4. Disables every dependency by default, then enables packages whose package name or source repository belongs to Flanksource.

The package-name rules currently cover GitHub Actions, Go modules, npm packages, Docker Hub images, GHCR images, and Quay images. The source-URL rule also covers other Renovate datasources when they resolve to a repository under `github.com/flanksource`.

### GitHub App setup

Create a GitHub App owned by the Flanksource organization. Webhooks and user authorization are not required. Configure these repository permissions, following Renovate's GitHub App guidance:

| Permission | Access |
| --- | --- |
| Administration | Read |
| Checks | Read and write |
| Commit statuses | Read and write |
| Contents | Read and write |
| Dependabot alerts | Read |
| Issues | Read and write |
| Metadata | Read |
| Pull requests | Read and write |
| Workflows | Read and write |

Configure **Members: read** under organization permissions. Install the App once on the Flanksource organization and grant it access to all repositories that Renovate should monitor.

The workflow reuses these organization secrets, which must be available to this repository:

- `FLANKSOURCE_APP_ID`: the App's numeric App ID.
- `FLANKSOURCE_APP_SECRET`: the complete PEM private key.

The App and its credentials are managed at organization level. The workflow's `owner` input deliberately omits a repository list, which creates a token covering all repositories granted to that installation.

### Operations

The workflow runs hourly at minute 17 and can also be started manually from the Actions tab. GitHub App installation tokens expire after one hour, so the job has a 55-minute timeout. If execution approaches that limit as the organization grows, split repository discovery across multiple jobs or narrower filters so each job gets its own token.

To add another Flanksource-owned registry or package namespace, add its pattern to the enabling rules in [`renovate-config.js`](./renovate-config.js). Changes take effect on the next run; no consumer-repository configuration or sync pull request is needed.

## Versioning

Workflows and actions are published as semantic versions. Use the major-version tag (for example, `@v1`) to receive compatible updates, or pin a full release tag (for example, `@v1.0.0`) for a fixed version. Do not pin to the default branch.

## Actions

<details>
<summary><strong>Free Disk Space</strong></summary>

A composite action that reclaims the preinstalled toolchains a hosted Ubuntu runner ships with. A hosted runner leaves only ~14–21 GB free on `/` — which is where `/var/lib/docker` lives — so a multi-stage image build that also exports a `mode=max` layer cache can run out of space.

Derived from [`jlumbroso/free-disk-space`](https://github.com/jlumbroso/free-disk-space) (MIT), with inputs passed through `env:` instead of being templated into the script body, concurrent removals, free space measured on `/` alone, and no blanket `|| true`.

**Usage:**

```yaml
jobs:
  docker:
    runs-on: ubuntu-latest
    steps:
      - uses: flanksource/action-workflows/actions/free-disk-space@v1

      - uses: actions/checkout@v4
      # ... docker build ...
```

Opt in to the slower or more destructive categories when a build needs them:

```yaml
      - uses: flanksource/action-workflows/actions/free-disk-space@v1
        with:
          docker-images: true
          tool-cache: true
```

**Inputs:**

| Input | Default | Removes |
| --- | --- | --- |
| `android` | `true` | `/usr/local/lib/android` (~9–12 GB) |
| `dotnet` | `true` | `/usr/share/dotnet` (~1.6–2.9 GB) |
| `haskell` | `true` | `/opt/ghc`, `/usr/local/.ghcup` (~5 GB) |
| `boost` | `true` | `/usr/local/share/boost` (~1 GB) |
| `codeql` | `true` | `/opt/hostedtoolcache/CodeQL` (~5 GB) |
| `large-packages` | `false` | Large apt packages — costs 2–3 min |
| `docker-images` | `false` | All preloaded Docker images |
| `tool-cache` | `false` | The whole `$AGENT_TOOLSDIRECTORY` (~8 GB) |
| `swap-storage` | `false` | Swap and `/mnt/swapfile` |

With the defaults this reclaims roughly 20–25 GB on `ubuntu-latest` in ~30–45 s.

**What it does:**

1. Records available space on `/`
2. Removes each enabled category concurrently, failing the step if a removal genuinely errors
3. Applies the opt-in apt / Docker / swap categories
4. Reports space reclaimed to the log and the job summary

**Notes:**

- On `ubuntu-*-arm` runners most of these paths do not exist. `rm -rf` no-ops on an absent path, so the action is safe there and simply reports a smaller delta — no architecture conditional is needed.
- `codeql` is ignored when `tool-cache` is enabled, since the tool cache already contains it.
- `tool-cache` removes the directory `setup-go`, `setup-node`, and friends install into. Only enable it in a job that runs no `setup-*` action.

</details>

## Workflows

<details>
<summary><strong>Push Helm Chart to flanksource/charts</strong></summary>

A reusable workflow that pushes Helm charts to the [flanksource/charts](https://github.com/flanksource/charts) repository after a Helm build.

**Usage:**

The calling workflow must upload the packaged `.tgz` chart as an artifact (default name: `helm-chart`) before calling this workflow.

```yaml
jobs:
  helm-package:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # ... version updates, helm package, etc.
      - uses: actions/upload-artifact@v4
        with:
          name: helm-chart
          path: "*.tgz"

  push-helm-chart:
    needs: helm-package
    uses: flanksource/action-workflows/.github/workflows/push-helm-chart.yml@v1
    with:
      filename_regex: "flanksource-ui-*.tgz"
      version: "1.4.180"
      pr_title: "Release 1.4.180 of flanksource/flanksource-ui"
    secrets:
      app_id: ${{ secrets.FLANKSOURCE_APP_ID }}
      app_private_key: ${{ secrets.FLANKSOURCE_APP_SECRET }}
```

**Inputs:**

- `filename_regex` (required): Pattern to match the helm chart file (e.g., `flanksource-ui-*.tgz`)
- `version` (required): Chart version (e.g., `1.4.180`)
- `pr_title` (required): Title for the pull request (e.g., `Release 1.4.180 of flanksource/flanksource-ui`)
- `artifact_name` (optional, default: `helm-chart`): Name of the uploaded artifact containing the `.tgz` file(s)

**Secrets:**

- `app_id` and `app_private_key`: GitHub App credentials, required when `token` is omitted. The App must be installed on `flanksource/charts` with Contents and Pull requests write access, and be allowed to merge the chart PR under the repository's branch rules. The workflow generates a short-lived token scoped to `charts`.
- `token` (optional): Existing GitHub token for chart publishing. When supplied, App token generation is skipped, preserving compatibility with existing callers.

**What it does:**

1. Downloads the helm chart artifact from the calling workflow
2. Clones the flanksource/charts repository (gh-pages branch)
3. Creates a new branch for the chart update
4. Copies the helm chart file(s) matching the filename regex
5. Updates the helm repository index
6. Commits and pushes the changes
7. Creates a pull request
8. Auto-merges the pull request and deletes the branch

</details>

<details>
<summary><strong>Create Semantic Release</strong></summary>

Computes the next semantic version from commits using [`semantic-release`](https://github.com/semantic-release/semantic-release), which respects the repo's `.releaserc` / `release.config.*`, and creates a GitHub release. Outputs the version and tag for downstream jobs. Callers can install extra plugins when their release config needs them.

**Usage:**

```yaml
jobs:
  create-release:
    permissions:
      contents: write
      issues: write
      pull-requests: write
    uses: flanksource/action-workflows/.github/workflows/create-release.yml@v1
    with:
      extra_plugins: |
        @semantic-release/git

  build:
    needs: create-release
    if: needs.create-release.outputs.published == 'true'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # ... build using needs.create-release.outputs.version ...
```

**Inputs:**

- `extra_plugins` (optional): newline-separated semantic-release plugins to install, such as `@semantic-release/git`.

**Secrets:**

- `token` (optional): token used for checkout, git push, and GitHub release operations. Defaults to the caller's `GITHUB_TOKEN`; grant the calling job `contents: write` and any required issue or pull-request permissions. Pass a PAT or GitHub App token when the automatic token is unsuitable.

**Outputs:**

- `published`: `'true'` when `semantic-release` determined a new version is due and a release was created. Always check this in dependent jobs.
- `version`: Computed semantic version without prefix (e.g., `1.2.3`). Empty when `published` is `'false'`.
- `tag`: Computed git tag including any prefix (e.g., `v1.2.3`). Empty when `published` is `'false'`.

**What it does:**

1. Checks out the calling repository with full history
2. Runs `semantic-release` normally so it creates the git tag, semantic-release notes, and GitHub release

</details>

<details>
<summary><strong>Publish Docker Image</strong></summary>

Builds and pushes Docker images with [`docker/build-push-action`](https://github.com/docker/build-push-action) on one builder. Optionally signs the pushed image digest using cosign keyless signing through GitHub Actions OIDC. Cosign signing is enabled by default. Use **Publish Multi-Platform Docker Image** below when each platform should build on a separate native runner.

**Usage:**

```yaml
jobs:
  docker:
    uses: flanksource/action-workflows/.github/workflows/publish-docker-image.yml@v1
    permissions:
      contents: read
      id-token: write
      packages: write
    with:
      dockerfile: build/Dockerfile
      context: .
      platforms: linux/amd64,linux/arm64
      image_tags: |
        docker.io/flanksource/config-db:v1.2.3
        docker.io/flanksource/config-db:latest
        ghcr.io/flanksource/config-db:v1.2.3
        public.ecr.aws/k4y9r6y5/config-db:v1.2.3
      login_to_ecr: true
      ecr_registry_type: public
      cosign: true
    secrets:
      docker_username: ${{ secrets.DOCKER_USERNAME }}
      docker_password: ${{ secrets.DOCKER_PASSWORD }}
      aws_access_key_id: ${{ secrets.ECR_AWS_ACCESS_KEY }}
      aws_secret_access_key: ${{ secrets.ECR_AWS_SECRET_ACCESS_KEY }}
```

**Inputs:**

- `image_tags` (required): Newline-separated full image tags to publish.
- `dockerfile` (optional, default: `Dockerfile`): Path to the Dockerfile.
- `context` (optional, default: `.`): Docker build context.
- `platforms` (optional, default: `linux/amd64`): Comma-separated target platforms.
- `build_args` (optional): Newline-separated Docker build args.
- `cosign` (optional, default: `true`): Sign pushed image digests using cosign keyless.
- `login_to_dockerhub` (optional, default: `true`): Log in to Docker Hub.
- `login_to_dhi` (optional, default: `false`): Log in to Docker Hardened Images (`dhi.io`) with the Docker Hub credentials, so the Dockerfile can use hardened base images.
- `login_to_ecr` (optional, default: `false`): Log in to Amazon ECR.
- `ecr_registry_type` (optional, default: `public`): Amazon ECR registry type: `public` or `private`.
- `aws_region` (optional, default: `us-east-1`): AWS region used for ECR login.

**Secrets:**

- `docker_username` / `docker_password`: Required when `login_to_dockerhub` or `login_to_dhi` is `true`.
- `ghcr_username` / `ghcr_token`: Optional for `ghcr.io` tags. Defaults to `github.actor` / `GITHUB_TOKEN`.
- `aws_access_key_id` / `aws_secret_access_key`: Required when `login_to_ecr` is `true`.

**Outputs:**

- `digest`: Published image digest from `docker/build-push-action`.

**What it does:**

1. Hardens the runner with `step-security/harden-runner` in audit mode
2. Frees disk space on the hosted runner
3. Checks out the calling repository
4. Logs in to Docker Hub and/or Amazon ECR as requested, and logs in to GHCR when `ghcr.io` tags are present
5. Builds and pushes the configured image tags
6. Installs cosign when `cosign` is enabled
7. Signs each unique image repository by digest, e.g. `repo/image@sha256:...`

</details>

<details>
<summary><strong>Publish Multi-Platform Docker Image</strong></summary>

Builds each target platform independently on a matching native GitHub-hosted runner. Platform images are pushed by digest, then a final job creates and signs the tagged multi-platform image indexes. Tags are not published until every platform build succeeds.

Use this workflow for native `linux/amd64` and `linux/arm64` builds. Use **Publish Docker Image** when a single multi-platform builder such as Docker Build Cloud should own the complete build.

**Usage:**

```yaml
jobs:
  docker:
    uses: flanksource/action-workflows/.github/workflows/publish-multi-platform-docker-image.yml@v1
    permissions:
      contents: read
      id-token: write
      packages: write
    with:
      dockerfile: build/Dockerfile
      image_tags: |
        docker.io/flanksource/config-db:v1.2.3
        docker.io/flanksource/config-db:latest
        public.ecr.aws/k4y9r6y5/config-db:v1.2.3
      login_to_ecr: true
      ecr_registry_type: public
    secrets:
      docker_username: ${{ secrets.DOCKER_USERNAME }}
      docker_password: ${{ secrets.DOCKER_PASSWORD }}
      aws_access_key_id: ${{ secrets.ECR_AWS_ACCESS_KEY }}
      aws_secret_access_key: ${{ secrets.ECR_AWS_SECRET_ACCESS_KEY }}
```

**Inputs:**

- `image_tags` (required): Newline-separated full image tags to publish. Every value must include an explicit tag.
- `dockerfile` (optional, default: `Dockerfile`): Path to the Dockerfile.
- `context` (optional, default: `.`): Docker build context.
- `platforms` (optional, default: `linux/amd64,linux/arm64`): Comma-separated platforms. Supported values are `linux/amd64` and `linux/arm64`.
- `amd64_runner` (optional, default: `ubuntu-latest`): Runner used for `linux/amd64`.
- `arm64_runner` (optional, default: `ubuntu-24.04-arm`): Runner used for `linux/arm64`.
- `build_args` (optional): Newline-separated Docker build args.
- `cache` (optional, default: `true`): Enable architecture-scoped GitHub Actions caches.
- `cache_mode` (optional, default: `min`): BuildKit cache export mode, either `min` or `max`.
- `cache_scope` (optional): Base cache scope. By default it is derived from the first image repository; the architecture is always appended.
- `cosign` (optional, default: `true`): Sign each published image index using cosign keyless.
- `login_to_dockerhub` (optional, default: `true`): Log in to Docker Hub.
- `login_to_ecr` (optional, default: `false`): Log in to Amazon ECR.
- `ecr_registry_type` (optional, default: `public`): Amazon ECR registry type: `public` or `private`.
- `aws_region` (optional, default: `us-east-1`): AWS region used for ECR login.

**Secrets:**

- `docker_username` / `docker_password`: Required when `login_to_dockerhub` is `true`.
- `ghcr_username` / `ghcr_token`: Optional for `ghcr.io` tags. Defaults to `github.actor` / `GITHUB_TOKEN`.
- `aws_access_key_id` / `aws_secret_access_key`: Required when `login_to_ecr` is `true`.
- `token`: Optional GitHub token exposed to the Docker build as the `GITHUB_TOKEN` BuildKit secret.

**Outputs:**

- `digest`: Published multi-platform digest for the first image repository.

**What it does:**

1. Validates the requested platforms and image tags
2. Maps `linux/amd64` to `ubuntu-latest` and `linux/arm64` to `ubuntu-24.04-arm` by default
3. Builds each platform in parallel without QEMU and pushes it by digest to every requested registry
4. Stores BuildKit caches in separate architecture-specific scopes
5. Downloads the platform digests only after every build succeeds
6. Creates each repository's tagged multi-platform image index
7. Signs each repository-specific image index digest using cosign keyless

</details>

<details>
<summary><strong>Publish Draft Release</strong></summary>

Flips an existing draft release to published at the end of a build pipeline once all artifacts have been uploaded.

**Usage:**

```yaml
jobs:
  publish:
    needs: [create-release, build]
    uses: flanksource/action-workflows/.github/workflows/publish-release.yml@v1
    with:
      tag: ${{ needs.create-release.outputs.tag }}
    secrets:
      app_id: ${{ secrets.FLANKSOURCE_APP_ID }}
      app_private_key: ${{ secrets.FLANKSOURCE_APP_SECRET }}
```

**Inputs:**

- `tag` (required): Git tag of the draft release to publish (e.g., `v1.2.3`).

**Secrets:**

- `token` (optional): token used to publish the draft GitHub release. When set, it is used instead of the GitHub App.
- `app_id` and `app_private_key`: GitHub App credentials, required when `token` is omitted. The App must be installed on the calling repository with Contents write access. The workflow generates a short-lived token scoped to that repository.

**What it does:**

1. Runs `gh release edit <tag> --draft=false` against the calling repository, which publishes the release and creates the underlying git tag.

</details>

<details>
<summary><strong>Mac Build</strong></summary>

Builds a repository on `mac-builder`, our own Intel Mac. It is meant to be the only workflow that the Mac's runner group allows.

The caller can't pass a script. The build commands are in [`mac/`](./mac), one script per repository, and the workflow takes them from the same commit as itself. So the commit that the runner group allows fixes the workflow and the scripts together.

| Repository | Targets |
| --- | --- |
| `telltale` | `test`, `mac`, `iphone`, `testflight` |
| `time-kiosk` | `test`, `mac`, `iphone` |

**Usage:**

```yaml
on:
  workflow_dispatch:

jobs:
  mac:
    uses: flanksource/action-workflows/.github/workflows/mac-build.yml@<full commit SHA>
    permissions:
      contents: read
    with:
      target: mac
      version: 1.2.3-rc.1
    secrets:
      certificates: ${{ secrets.MACOS_CERTIFICATES }}
      certificates_password: ${{ secrets.MACOS_CERTIFICATES_PASSWORD }}
```

**Inputs:**

- `target` (required): what to build, from the table above.
- `version` (default: `0.0.0-dev`): version to build, without a prefix.
- `go_version_file` (default: `go.mod`): file naming the Go version to install.
- `artifact_name` (default: the target): name of the artifact with what was built, kept for 7 days. `test` and `testflight` upload nothing.
- `timeout_minutes` (default: `60`): minutes after which the build is stopped.

**Secrets**, all optional. Without `certificates` the build is unsigned:

- `certificates` and `certificates_password`: Base64 of a `.p12` and its password.
- `provisioning_profile`: Base64 of a profile. `testflight` needs it.
- `notary_key`, `notary_key_id` and `notary_issuer_id`: an App Store Connect API key, to notarize and for `testflight`.

**Give secrets only to `mac` and `testflight`.** `test` and `iphone` run the repository's own test code, which could read them.

**What it does:**

1. Stops unless the calling workflow was started by hand and `mac/` has a script for its repository. **This protects the Mac:** a pull request from a fork can call this workflow, but can't start it by hand.
2. Runs the script on the Mac, which takes one job at a time and is kept between jobs.
3. Removes the certificates and keys, also after a failure, and uploads what was built.

**What the fixed scripts don't prevent:** the source code is still the caller's. Tests run it, and an XcodeGen project file can name commands to run. So whoever can push to a listed repository and start its workflow can still run code on the Mac.

Nobody is signed in to the Mac's desktop, so it can't open Mac apps. It can't run Apple Silicon programs either.

**Allow only this workflow on the Mac:** in the organization's Actions settings, open the runner group, choose **Selected workflows** and enter the line below. Callers must use the same commit, so change both together, also after a change to a script.

```
flanksource/action-workflows/.github/workflows/mac-build.yml@<full commit SHA>
```

</details>
