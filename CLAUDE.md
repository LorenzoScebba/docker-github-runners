# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project purpose

Hardened drop-in replacement for [`myoung34/docker-github-actions-runner`](https://github.com/myoung34/docker-github-actions-runner) on Ubuntu 24.04 noble.
Identical entrypoint/env-var contract; the difference is in what gets shipped and patched to eliminate the CVE cluster that dominates the upstream image's grype
scan.

Typically deployed as ephemeral containers with a mounted `/var/run/docker.sock`, using env vars `RUNNER_NAME`, `RUNNER_SCOPE`, `ORG_NAME`, `APP_ID`,
`APP_PRIVATE_KEY`, `EPHEMERAL` to register against a GitHub org via GitHub App auth.

## Build commands

```bash
# Standard local build (amd64)
docker build -t hardened-runner:noble .

# With docker daemon (adds containerd.io — reintroduces GHSA-p77j-4mvh-x3m3)
docker build --build-arg INSTALL_DOCKER_DAEMON=true -t hardened-runner:noble-dind .

# Scan the built image for distinct CVE IDs
grype docker:hardened-runner:noble -o json | jq '[.matches[].vulnerability.id] | unique | sort'

# Produce a before/after diff (requires scan.sh)
bash scan.sh
```

There are no unit tests. Correctness is mostly validated by `grype` scan and the CI gate in `build.yml`; the one exception is
[`scripts/test/dind-smoke.sh`](scripts/test/dind-smoke.sh), a daemon-level smoke test for the `-dind` variant (does `dockerd` start, does a nested
`docker run` work, does the `docker-ready.sh` CMD wrapper behave) that `build.yml` runs on the `dind` matrix leg. It cannot cover an actual GitHub Actions
job through a real runner registration — see [`TODO.md`](TODO.md).

## Post-build verification

After every `docker build`, verify each newly added binary is actually present in the final image:

```bash
docker run --rm --entrypoint <tool> hardened-runner:noble version
```

Docker layer caching can cause an install step to be skipped silently (e.g. a previous failed build leaves no cache, but a prior successful build's layer is reused). A smoke test catches this immediately rather than at runtime.

## Architecture

### Two-stage Dockerfile

The `gitlfs` stage (`--platform=$BUILDPLATFORM`) builds git-lfs from source against a current Go toolchain, cross-compiling with `GOOS`/`GOARCH` (CGO off, no
QEMU). The upstream release binary ships a stale Go that carries the 2026 stdlib CVE cluster; rebuilding from source eliminates them. The stage also clones the
git-lfs tag (rather than `go install`-ing it) so it can `go get` forced upgrades of `golang.org/x/net` and `golang.org/x/crypto` — the source tag still pins
versions carrying the 2026 `x/net`/`x/crypto` critical batch (`GO-2026-5005..5026`).

The `ubuntu:noble` final stage:

1. `apt-get upgrade -y` (runs **before** any tool install — closes OS CVE tail)
2. Copies `scripts/gosu` shim (replaces the stale-Go apt `gosu` package; uses `setpriv` from util-linux)
3. Runs `scripts/install-tools.sh` (Docker CLI, git, gh, yq, aws-cli, powershell, kubectl, helm, Node.js). helm comes from the official `get.helm.sh` release (
   not the lagging buildkite apt repo); Node.js + npm come from NodeSource (not Ubuntu apt, which drags in a stale Debian node-* tree).
4. Copies git-lfs from the builder stage
5. Installs the runner tarball via `scripts/install_actions.sh`
6. Copies `entrypoint.sh`, `token.sh`, `app_token.sh` verbatim from upstream

### Key security decisions (and why they're where they are)

| Decision                                                 | Location                          | CVE(s) eliminated                                                |
|----------------------------------------------------------|-----------------------------------|------------------------------------------------------------------|
| `gosu` → `setpriv` shim                                  | `scripts/gosu` + Dockerfile       | CVE-2024-24790, CVE-2025-22871, GO-2024-2887, GO-2025-3563       |
| Docker daemon opt-in (`INSTALL_DOCKER_DAEMON=false`)     | `scripts/install-tools.sh`        | containerd/grpc CVE surface (see README "Docker-in-Docker")      |
| git-lfs source build + forced `x/net`/`x/crypto`/`klauspost/compress` bump | `gitlfs` stage  | CVE-2025-68121, CVE-2026-27143, GO-2026-4337, GO-2026-5005..5026, GO-2026-6612, GO-2026-6860, GO-2026-6865 |
| helm from `get.helm.sh` release (not buildkite apt)      | `install-tools.sh` `install_helm` | GO-2026-5005..5026 (`x/net`/`x/crypto` in helm)                  |
| Node.js from NodeSource (not Ubuntu apt `npm`)           | `install-tools.sh` `install_node` | CVE-2026-33937 (handlebars), CVE-2023-45133 (@babel/traverse)    |
| Unfixable upstream Criticals ignored, location-scoped    | `.grype.yaml`                     | — (tracked residuals; each has a README row + `TODO.md` item)    |
| Container tools opt-in (`INSTALL_CONTAINER_TOOLS=false`) | `scripts/install-tools.sh`        | stale-Go Ubuntu-universe binaries                                |

### gosu shim

`scripts/gosu` is a POSIX shell wrapper around `setpriv`. It preserves the `gosu user:group cmd` and `gosu user cmd` call signatures that `entrypoint.sh` relies
on. It lives at `/usr/sbin/gosu` in the image so `entrypoint.sh` (`/usr/sbin/gosu runner "$@"`) works with zero changes.

### Runtime scripts

`entrypoint.sh`, `token.sh`, and `app_token.sh` are copied verbatim from upstream and **must not be patched** unless syncing a new upstream version.
`entrypoint.sh` handles runner registration via GitHub App (`APP_ID`/`APP_PRIVATE_KEY`) or PAT (`ACCESS_TOKEN`), deregistration on SIGTERM/EXIT, optional
`RUN_AS_ROOT`, and docker GID reconciliation for socket mounts.

### Metrics hooks (`scripts/hooks/`)

Opt-in fleet observability, gated entirely on `RUNNER_METRICS_STATSD_ADDR` — unset and every script below is a no-op/passthrough, so the image stays a
byte-for-byte drop-in. Delivery is statsd-over-UDP through bash's `/dev/udp`, deliberately adding **no package** (and no CVE surface) to the image. See the
README "Runner metrics" section for the operator-facing docs.

`lib.sh` is the shared library (sourced, never executed); the rest are entry points wired up in the Dockerfile:

| Script            | Wired up as                                                        | Reports                                                    |
|-------------------|--------------------------------------------------------------------|------------------------------------------------------------|
| `runner-run.sh`   | `CMD` wrapper around `Runner.Listener`                              | seeds idle state, forks `heartbeat.sh` + the offline watcher |
| `heartbeat.sh`    | forked by `runner-run.sh`                                           | re-emits the idle/busy gauge on an interval (TTL self-heal)  |
| `job-started.sh`  | `ACTIONS_RUNNER_HOOK_JOB_STARTED`                                   | flips state to busy; `jobs_started_total`                    |
| `job-completed.sh`| `ACTIONS_RUNNER_HOOK_JOB_COMPLETED`                                 | back to idle; `jobs_completed_total` + duration              |
| `config-run.sh`   | **installed as `/actions-runner/config.sh`**; the runner's own script is moved to `config.real.sh` | `api_rate_limit_remaining` at registration |

**Do not "simplify" the `config-run.sh` indirection.** The rate-limit header is only ever on the response to the registration call `Runner.Listener` makes
internally over TLS, so no runtime script can observe it directly — and a pre-minted `RUNNER_TOKEN` deployment has no credential left in the container to ask
`/rate_limit` with afterwards. The wrapper works by enabling the runner's own `GITHUB_ACTIONS_RUNNER_HTTPTRACE` for the registration invocation *only*, then
parsing `_diag/Runner_*.log`. Two constraints are load-bearing: it must preserve `config.sh`'s exit code (`entrypoint.sh` aborts the container on a failed
registration), and the trace must never be set as a plain image-level `ENV` — that would dump every job's HTTP traffic for the runner's whole lifetime.
The interception works because `entrypoint.sh` invokes `./config.sh` relative to `/actions-runner`, so the wrapper needs no change to any protected file.

### Docker-in-Docker hook (`scripts/hooks/docker-ready.sh`)

CMD wrapper, chained ahead of `runner-run.sh` in the Dockerfile `CMD`
(`docker-ready.sh` → `runner-run.sh` → `Runner.Listener`). Only does anything
when `START_DOCKER_SERVICE=true` (the existing var `entrypoint.sh` itself
checks before running `service docker start`) — otherwise it's a plain
`exec "$@"`, zero overhead. See README "Docker-in-Docker" for the operator
docs and [`TODO.md`](TODO.md) for what's still unverified.

Same "wrap, don't patch" reasoning as `config-run.sh`: `entrypoint.sh` already
starts `dockerd` via `service docker start`, but that call returns as soon as
the init script forks the daemon, not once it's actually accepting
connections — a real gap on a cold `/var/lib/docker` (graph-driver init).
Since `entrypoint.sh` can't be patched, this wrapper polls `docker info`
(bounded by `DOCKER_READY_TIMEOUT`, default 30s) before handing off to the
real CMD, and fail-opens with a warning on timeout rather than blocking the
container forever. It also forks a watcher — the same PID-polling trick
`runner-run.sh` uses for its offline metric — that runs `service docker stop`
once the real CMD exits, since nothing else in the container's init tree
would otherwise flush the daemon on a graceful `docker stop`.

### CI workflow (`build.yml`)

Triggers on `workflow_dispatch` and on push to `master` touching the
Dockerfile/scripts/`.grype.yaml`/`.dockerignore`/the workflow itself. Runs as
a 2-leg matrix (`dind: [false, true]`) so the default and `-dind`
(`INSTALL_DOCKER_DAEMON=true`) images are built, scanned, and tagged from one
version/tag source of truth — they can't drift out of sync. Per leg:

1. Compute version tags by grepping `ARG GH_RUNNER_VERSION` from the Dockerfile — the Dockerfile is the **single source of truth** for the runner version.
   The `dind` leg suffixes every tag with `-dind`.
2. Build amd64 + load locally (scan requires a local image; `--load` is incompatible with multi-arch).
3. grype scan with `severity-cutoff: critical` and `only-fixed: true` — only fails the build for fixable Criticals. `anchore/scan-action` auto-reads
   `.grype.yaml` at the repo root for ignore rules (runner-bundled node20/npm, crane stdlib, `-dind` containerd/runc `x/net`); each ignore is tracked in the README "CVEs left unfixed"
   table and must be re-audited on version bumps. `INSTALL_DOCKER_DAEMON=true` adds the `containerd.io` `x/net` Criticals (ignored, location-scoped) plus High-severity
   residuals (all tracked in the README table).
4. Upload SARIF to GitHub Security tab, tagged with a `dind-<bool>` category so the two legs' uploads don't overwrite each other.
5. Push multi-arch (`linux/amd64,linux/arm64`) with tags `<ver>-ubuntu-noble[-dind]`, `ubuntu-noble[-dind]`, and
   `<ver>-ubuntu-noble[-dind]-<short-sha>`.

The CI gate does **not** block on High-severity findings — these are tracked in the README "CVEs left unfixed" table and are either unfixable upstream or will
auto-resolve on the next `apt upgrade` / tool release.

### E2E workflow (`e2e.yaml`)

Runs on PRs touching the Dockerfile/scripts/`.grype.yaml`/`.dockerignore`/itself. Also a matrix, now 2 arches × 2 `dind` states (4 legs total: the `dind`
axis is crossed with the `arch` `include` list). Grype-scans each leg the same way `build.yml` does and posts/updates one sticky PR comment per leg
(marker includes the arch+dind suffix so the 4 legs' comments don't collide). Then, unlike `build.yml`, it actually **runs** the built image:

1. Starts the container with `--entrypoint sleep infinity` (skips runner registration — no credentials in this job) and either the host socket mount
   (default leg) or `--privileged --tmpfs /var/lib/docker` (dind leg — see README "Docker-in-Docker" for why the tmpfs is load-bearing, not cosmetic).
2. **dind leg only:** `docker exec ... service docker start` and polls `docker info` until ready — this replicates what `entrypoint.sh` /
   `docker-ready.sh` do on a real deployment, since overriding the entrypoint to `sleep` skips that path entirely.
3. Checks tool availability (`docker exec ... <tool> --version`), plus `dockerd`/`containerd`/`runc` on the dind leg only.
4. Runs `docker exec ... docker run --rm alpine:3.20 ...` — proves nested container execution works, via the host socket on the default leg or the
   container's own freshly-started `dockerd` on the dind leg. Same assertion, different transport.

This is the closest thing in this repo to an actual DinD end-to-end test; what it still cannot cover is a real GitHub Actions job running through an actual
runner registration (needs live org/repo credentials) — see [`TODO.md`](TODO.md).

## Versioning

To bump the runner version, edit `ARG GH_RUNNER_VERSION` in `Dockerfile` only — the workflow reads it at build time. See `UPDATING.md` for all pinned vs.
auto-refreshed components.

## Tracking / re-audit

`TODO.md` is the checklist of temporary hardening workarounds and outstanding verification (e.g. the `.grype.yaml` ignores, the git-lfs
forced `x/net`/`x/crypto`/`klauspost/compress` bump, the unrun full build+scan). **Walk it on every version bump and scheduled rebuild**, and keep it in sync: every `.grype.yaml`
ignore must have both a README "CVEs left unfixed" row and an open `TODO.md` item; delete an item once its workaround is no longer needed.