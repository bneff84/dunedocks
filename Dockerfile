# dunedocks — Dune: Awakening self-hosted server, packaged as a single Docker image.
#
# Design: debian-slim base (chosen for steamcmd compatibility — Alpine + gcompat
# is a known pain point), with the upstream k3s binary dropped in. No host-level
# k3s install; k3s runs inside this container only.
#
# At runtime: requires --privileged (k3s needs cgroup mounts, network namespace
# creation, iptables, and to be able to start containerd). All persistent state
# lives in /data/{steam,k3s,world} which the user mounts as Docker volumes.

FROM debian:trixie-slim

# Pin upstream versions to what Funcom's Alpine VM uses (extracted from their VHDX).
ARG K3S_VERSION=v1.34.5+k3s1
ARG K3S_SHA256_AMD64=""  # left blank for v0; can pin later

ENV DEBIAN_FRONTEND=noninteractive \
    DUNEDOCKS_HOME=/opt/dunedocks \
    K3S_DATA_DIR=/var/lib/rancher/k3s \
    PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin \
    EDITOR=nano

# `battlegroup edit-advanced` runs `kubectl edit` which falls back to $EDITOR
# (then vi). We ship nano and point EDITOR at it so the raw-YAML editor works.

# Runtime deps:
# - bash, coreutils, findutils, sed, gawk: scripting
# - ca-certificates, curl, wget: TLS + downloads
# - jq: JSON manipulation
# - tar, gzip, xz-utils: tarball handling (steam content + image imports)
# - openssl: secret/cert generation
# - iptables, ipset, conntrack, kmod, iproute2: k3s networking + node IP detect
# - lib32gcc-s1: steamcmd is a 32-bit binary on Linux
# - libcap2-bin, libsemanage2: k3s/containerd helpers
# - procps, util-linux: ps, mount, etc. that k3s shells out to
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash coreutils findutils sed gawk \
        ca-certificates curl wget \
        jq \
        tar gzip xz-utils \
        openssl \
        iptables ipset conntrack kmod iproute2 \
        lib32gcc-s1 \
        libcap2-bin \
        procps util-linux \
        nano \
    && rm -rf /var/lib/apt/lists/*

# Install k3s binary (no systemd, no service install — just the binary).
# We pull the exact version Funcom ships in their Alpine VM (extracted from
# their VHDX). GitHub's release URLs require the '+' in the version to be
# percent-encoded; we precompute the URL-safe form to avoid bash-isms in
# Docker's default /bin/sh.
ARG K3S_VERSION_URL=v1.34.5%2Bk3s1
RUN curl -fsSL "https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION_URL}/k3s" -o /usr/local/bin/k3s \
    && chmod 0755 /usr/local/bin/k3s \
    && /usr/local/bin/k3s --version

# k3s embeds kubectl and ctr as subcommands. Expose them as top-level binaries
# so docker exec is more ergonomic.
RUN ln -s /usr/local/bin/k3s /usr/local/bin/kubectl \
    && ln -s /usr/local/bin/k3s /usr/local/bin/crictl \
    && ln -s /usr/local/bin/k3s /usr/local/bin/ctr

# steamcmd: official linux tarball, extracted under /opt/steamcmd.
# We do NOT bake any Funcom content into the image — steamcmd runs at first
# boot and downloads everything into /data/steam (the user's volume).
RUN mkdir -p /opt/steamcmd \
    && curl -fsSL https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz \
       | tar xz -C /opt/steamcmd \
    && /opt/steamcmd/steamcmd.sh +quit  # one-time self-update; populates linux32/

# `steamcmd` launcher. NOT a symlink: steamcmd.sh resolves its install dir via
# `dirname "$0"` with no realpath, so a symlink would make it look for
# linux32/ next to the symlink. A wrapper that execs the real path keeps $0
# correct.
RUN printf '#!/bin/sh\nexec /opt/steamcmd/steamcmd.sh "$@"\n' > /usr/local/bin/steamcmd \
    && chmod 0755 /usr/local/bin/steamcmd

# Our orchestration scripts and manifests.
COPY image/ ${DUNEDOCKS_HOME}/
RUN chmod 0755 ${DUNEDOCKS_HOME}/entrypoint.sh \
    && find ${DUNEDOCKS_HOME}/lib -maxdepth 1 -type f -exec chmod 0755 {} +

# `sudo` shim: Funcom's upstream battlegroup.sh calls `sudo kubectl`. We run
# as root already, so the shim just strips sudo and execs. Placed in
# /usr/local/sbin which precedes /usr/sbin on PATH.
RUN cp ${DUNEDOCKS_HOME}/lib/sudo /usr/local/sbin/sudo \
    && chmod 0755 /usr/local/sbin/sudo

# `battlegroup` CLI passthrough — `docker exec <ctr> battlegroup status`, etc.
# Resolves to the steam-downloaded upstream script at runtime.
RUN printf '#!/bin/sh\nexec /data/steam/scripts/battlegroup.sh "$@"\n' > /usr/local/bin/battlegroup \
    && chmod 0755 /usr/local/bin/battlegroup

# Persistent state lives under /data — declare the dirs so volume mounts have
# a target even when no host bind-mount is specified. The upstream scripts
# expect the download tree at /home/dune/.dune/download; symlink it to our
# /data/steam so `battlegroup update` etc. resolve paths correctly.
RUN mkdir -p /data/steam /data/k3s /data/world ${K3S_DATA_DIR} /home/dune/.dune \
    && ln -sfn /data/steam /home/dune/.dune/download

# Public ingress:
#   31982/tcp        — game RabbitMQ (AMQP/TLS), the RMQ NodePort
#   7777-7810/udp    — game-server traffic. Each map server uses hostNetwork
#                      and binds UDP 7776+PartitionIndex; Funcom's docs put the
#                      player-facing range at 7777-7810 (up to 34 partitions).
EXPOSE 31982/tcp
EXPOSE 7777-7810/udp

# Health = in-container k3s API answers /readyz. Generous start-period: a
# cold boot does steamcmd + k3s init + operator install before it's useful.
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --retries=3 \
    CMD /opt/dunedocks/lib/healthcheck.sh

# Useful default labels.
LABEL org.opencontainers.image.title="dunedocks — Dune: Awakening self-hosted server" \
      org.opencontainers.image.source="https://github.com/" \
      org.opencontainers.image.description="Single-container k3s+steamcmd packaging of Funcom's Dune: Awakening self-hosted server." \
      org.opencontainers.image.licenses="MIT"

ENTRYPOINT ["/opt/dunedocks/entrypoint.sh"]
CMD []
