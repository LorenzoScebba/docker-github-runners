# syntax=docker/dockerfile:1
#
# Hardened, drop-in replacement for myoung34/github-runner:<ver>-ubuntu-noble.
# Same entrypoint/env-var contract; the difference is in what gets shipped and
# patched. See README for the grype-verified CVE rationale behind each decision.
#
# ---------------------------------------------------------------------------
# git-lfs builder. The upstream git-lfs RELEASE binary is built against a Go
# (go1.25.3) that still carries the newest 2026 stdlib CVEs (CVE-2025-68121,
# CVE-2026-27143, GO-2026-4337) — fixes exist in Go but no rebuilt git-lfs
# release ships them yet. So we compile git-lfs ourselves with a current Go.
# Runs native on the build host and cross-compiles to the target arch (pure
# Go, CGO off) — no QEMU.
#
# We also force-upgrade golang.org/x/net, golang.org/x/crypto and
# github.com/klauspost/compress: git-lfs release tags lag on these. v3.8.1's
# go.mod pins x/net v0.57.0, which carries GO-2026-6612 (Critical, fixed in
# v0.60.0) and GO-2026-6860 (High, fixed in v0.62.0), and klauspost/compress
# v1.19.1 (GO-2026-6865, High, fixed in v1.20.2); earlier tags carried the
# 2026 GO-2026-5005..5026 batch. So we `go get` the fixed versions before
# building.
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM golang:1 AS gitlfs
ARG GIT_LFS_VERSION="3.8.1"
ARG GO_X_NET_VERSION="v0.64.0"
ARG GO_X_CRYPTO_VERSION="v0.60.0"
ARG GO_KLAUSPOST_COMPRESS_VERSION="v1.20.5"
ARG TARGETOS
ARG TARGETARCH
ENV CGO_ENABLED=0
RUN git clone --depth 1 --branch "v${GIT_LFS_VERSION}" \
      https://github.com/git-lfs/git-lfs.git /src
WORKDIR /src
RUN go get "golang.org/x/net@${GO_X_NET_VERSION}" "golang.org/x/crypto@${GO_X_CRYPTO_VERSION}" \
      "github.com/klauspost/compress@${GO_KLAUSPOST_COMPRESS_VERSION}" \
  && go mod tidy
RUN mkdir -p /out \
  && GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" go build -o /out/git-lfs .

# ---------------------------------------------------------------------------
FROM ubuntu:noble

LABEL org.opencontainers.image.title="hardened-github-runner" \
      org.opencontainers.image.description="Self-hosted GitHub Actions runner (drop-in for myoung34/github-runner) with the vulnerability cluster removed" \
      org.opencontainers.image.source="https://github.com/lorenzoscebba/docker-github-runners" \
      org.opencontainers.image.licenses="GPL-3.0"

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    DEBIAN_FRONTEND=noninteractive \
    AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Runner version and identity. Bumping GH_RUNNER_VERSION also refreshes the
# npm deps bundled under /actions-runner/externals (fix #4).
ARG GH_RUNNER_VERSION="2.338.2"
ARG TARGETPLATFORM
ARG TARGETARCH

# Build knobs (CVE-driven defaults — see install-tools.sh and README).
#   INSTALL_DOCKER_DAEMON: adds dockerd + containerd.io for docker-in-docker.
#     OFF by default — containerd embeds the grpc CVE and host-socket runners
#     don't need it.
#   INSTALL_CONTAINER_TOOLS: podman/buildah/skopeo/CNI (stale-Go). OFF.
# git-lfs is always included, compiled from source in the `gitlfs` stage above.
ARG INSTALL_DOCKER_DAEMON="false"
ARG INSTALL_CONTAINER_TOOLS="false"
ARG INSTALL_POWERSHELL="true"
ARG KUBECTL_MINOR_VERSION="1.36"
# helm is pulled from the official get.helm.sh release (the buildkite apt repo
# lags and ships a helm built against the vulnerable x/net/x/crypto). 3.21.2 is
# the first helm 3.x with the fixed deps. Node.js comes from NodeSource — the
# Ubuntu apt npm drags in a stale Debian node-* tree (handlebars/babel CVEs).
ARG HELM_VERSION="3.22.2"
ARG NODE_MAJOR="24"

ARG RUNNER_UID="1001"
ARG RUNNER_GID="121"
ARG DOCKER_GID="500"

# ---------------------------------------------------------------------------
# 1. Patch the OS-package CVE tail (apt upgrade) and 2. strip snapd.
#    Essentials + apt-sourced tools installed here; everything cleaned at the
#    end of the file so no apt lists are baked into the image (fix #5).
# ---------------------------------------------------------------------------
RUN echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen \
  && apt-get update \
  && apt-get upgrade -y \
  && apt-get install -y --no-install-recommends \
       apt-transport-https \
       bc \
       build-essential \
       ca-certificates \
       curl \
       default-jdk \
       dirmngr \
       dumb-init \
       gettext \
       gnupg \
       gpg-agent \
       inetutils-ping \
       jq \
       libc-bin \
       libcurl4-openssl-dev \
       libpq-dev \
       libyaml-dev \
       locales \
       lsb-release \
       openssh-client \
       pkg-config \
       postgresql-client \
       python3 \
       python3-pip \
       python3-setuptools \
       python3-venv \
       rsync \
       sudo \
       tar \
       unzip \
       util-linux \
       wget \
       zip \
       zlib1g-dev \
       zstd \
       libgtk-3-0t64 \
       libgbm-dev \
       libnotify-dev \
       libnss3 \
       libxss1 \
       libasound2t64 \
       libxtst6 \
       xauth \
       xvfb \
  && locale-gen \
  && ( apt-get purge -y --auto-remove snapd 2>/dev/null || true ) \
  && rm -rf /var/lib/snapd /snap \
  && printf '[global]\nbreak-system-packages = true\n' > /etc/pip.conf

# Browser for CI (Cypress/Playwright/Selenium) is installed further down by
# install-tools.sh (install_chrome) — Google Chrome stable from Google's own
# apt repo. Its runtime libs (libnss3/libgtk/libgbm/libasound/xvfb/...) are
# installed here so the apt transaction below has them available.

# Replace gosu (stale-Go binary, dominant CVE source) with a setpriv shim that
# preserves its "switch user + init groups + exec" behaviour. The apt gosu is
# intentionally never installed; this shim takes its canonical path so
# entrypoint.sh (`/usr/sbin/gosu runner ...`) works unchanged.
COPY --chmod=0755 scripts/gosu /usr/sbin/gosu
RUN apt-get purge -y gosu 2>/dev/null || true

# ---------------------------------------------------------------------------
# 3. Toolchain: Docker CLI + buildx + compose, git, gh, yq, aws, powershell.
#    Docker daemon / container tooling / git-lfs gated — see install-tools.sh.
# ---------------------------------------------------------------------------
COPY scripts/install-tools.sh /tmp/install-tools.sh
RUN INSTALL_DOCKER_DAEMON="${INSTALL_DOCKER_DAEMON}" \
    INSTALL_CONTAINER_TOOLS="${INSTALL_CONTAINER_TOOLS}" \
    INSTALL_POWERSHELL="${INSTALL_POWERSHELL}" \
    KUBECTL_MINOR_VERSION="${KUBECTL_MINOR_VERSION}" \
    HELM_VERSION="${HELM_VERSION}" \
    NODE_MAJOR="${NODE_MAJOR}" \
    /tmp/install-tools.sh \
  && rm -f /tmp/install-tools.sh

# git-lfs compiled with a current Go (see the `gitlfs` stage). Configure the
# system-wide smudge/clean filters so `git clone` of LFS repos works.
COPY --from=gitlfs /out/git-lfs /usr/local/bin/git-lfs
RUN git-lfs install --system --skip-repo

# ---------------------------------------------------------------------------
# 4. Users and sudoers
# ---------------------------------------------------------------------------
RUN sed -e 's/Defaults.*env_reset/Defaults env_keep = "HTTP_PROXY HTTPS_PROXY NO_PROXY FTP_PROXY http_proxy https_proxy no_proxy ftp_proxy"/' -i /etc/sudoers \
  && echo '%sudo ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers \
  && ( groupadd -g "${DOCKER_GID}" docker 2>/dev/null || groupmod -g "${DOCKER_GID}" docker ) \
  && ( groupadd -g "${RUNNER_GID}" runner || groupadd runner ) \
  && ( userdel -r ubuntu 2>/dev/null || true ) \
  && useradd -mr -d /home/runner -u "${RUNNER_UID}" -g runner runner \
  && usermod -aG sudo runner \
  && usermod -aG docker runner

# ---------------------------------------------------------------------------
# 5. GitHub Actions runner
# ---------------------------------------------------------------------------
WORKDIR /actions-runner
COPY scripts/install_actions.sh /actions-runner/install_actions.sh
RUN mkdir -p /opt/hostedtoolcache \
  && chmod +x /actions-runner/install_actions.sh \
  && /actions-runner/install_actions.sh "${GH_RUNNER_VERSION}" "${TARGETPLATFORM}" \
  && rm /actions-runner/install_actions.sh \
  && chown -R runner /_work /actions-runner /opt/hostedtoolcache

# ---------------------------------------------------------------------------
# Prometheus metrics hooks (opt-in via RUNNER_METRICS_STATSD_ADDR at runtime).
# The runner invokes job-started/completed.sh at each job boundary; the CMD is
# wrapped by runner-run.sh so an idle runner is observable too. Emission is
# statsd-over-UDP using bash's built-in /dev/udp — no new package, no CVE
# delta. When RUNNER_METRICS_STATSD_ADDR is unset the hooks are no-ops and the
# wrapper is a transparent passthrough, so behaviour is identical to upstream.
# See README "Runner metrics".
# ---------------------------------------------------------------------------
COPY --chmod=0755 scripts/hooks/ /actions-runner/hooks/
ENV ACTIONS_RUNNER_HOOK_JOB_STARTED=/actions-runner/hooks/job-started.sh \
    ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/actions-runner/hooks/job-completed.sh

# Move the runner's own config.sh aside and put config-run.sh in its place, so
# `./config.sh` from entrypoint.sh routes through the wrapper. It briefly turns
# on the runner's built-in HTTP trace to read the GitHub rate-limit header off
# the registration response, then execs/returns exactly as the real script
# would. Transparent (a plain exec of config.real.sh) unless metrics are on.
# See README "Runner metrics" and the header of config-run.sh.
RUN mv /actions-runner/config.sh /actions-runner/config.real.sh \
  && cp /actions-runner/hooks/config-run.sh /actions-runner/config.sh \
  && chmod +x /actions-runner/config.real.sh /actions-runner/config.sh \
  && chown runner:runner /actions-runner/config.real.sh /actions-runner/config.sh

# ---------------------------------------------------------------------------
# Runtime scripts + final cache cleanup (fix #5)
# ---------------------------------------------------------------------------
COPY scripts/token.sh scripts/entrypoint.sh scripts/app_token.sh /
RUN chmod +x /token.sh /entrypoint.sh /app_token.sh \
  && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

ENTRYPOINT ["/entrypoint.sh"]
# CMD is wrapped by docker-ready.sh (transparent unless START_DOCKER_SERVICE=
# true — see the DinD README section) then runner-run.sh (transparent unless
# metrics are enabled); it execs the listener below unchanged.
CMD ["/actions-runner/hooks/docker-ready.sh", "/actions-runner/hooks/runner-run.sh", "./bin/Runner.Listener", "run", "--startuptype", "service"]
