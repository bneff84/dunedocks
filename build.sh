#!/usr/bin/env bash
# dunedocks build script — the single command that produces the deployable image.
#
# Usage:
#   ./build.sh                     # build with defaults
#   IMAGE_TAG=v0.1.0 ./build.sh    # tag override
#   IMAGE_NAME=ghcr.io/foo/bar ./build.sh
#
# Prerequisites: docker. Nothing else.
set -euo pipefail

IMAGE_NAME="${IMAGE_NAME:-dunedocks/dune-awakening-server}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
FULL_REF="${IMAGE_NAME}:${IMAGE_TAG}"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$repo_root"

if ! command -v docker >/dev/null 2>&1; then
    echo "build.sh: docker is required but not in PATH" >&2
    exit 1
fi

echo "Building ${FULL_REF} ..."
docker build \
    --pull \
    --tag "${FULL_REF}" \
    --tag "${IMAGE_NAME}:latest" \
    .

cat <<EOF

Built ${FULL_REF}.

Quick smoke test:
  docker run --rm --privileged --cgroupns=host --name dunedocks-test \\
      -v dune-steam:/data/steam \\
      -v dune-k3s:/data/k3s \\
      -v dune-world:/data/world \\
      -e FLS_TOKEN=fake-token-for-poc \\
      -e WORLD_NAME="POC World" \\
      -e WORLD_REGION="North America" \\
      -p 31982:31982/tcp \\
      -p 7777-7810:7777-7810/udp \\
      ${FULL_REF}

Interactive exec (for M1 manual bring-up):
  docker run --rm --privileged --cgroupns=host --name dunedocks-dev -d \\
      -v "/home/brian/.steam/debian-installation/steamapps/common/Dune Awakening Self-Hosted Server:/data/steam:ro" \\
      -v dunedocks-k3s:/data/k3s \\
      -v dunedocks-world:/data/world \\
      ${FULL_REF}
  docker exec -it dunedocks-dev bash

Note: --cgroupns=host is required on cgroup v2 hosts (most modern Linux
distros). Without it, the kubelet can't create its pod cgroup hierarchy.
EOF
