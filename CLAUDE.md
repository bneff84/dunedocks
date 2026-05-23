# dunedocks — Dune: Awakening Self-Hosted Server, dockerized for Linux

## What this project is

A Linux-native runtime for Funcom's "Dune: Awakening Self-Hosted Server" distribution. The official setup guide (https://duneawakening.com/self-hosted-servers/) requires Windows + Hyper-V/VT-x. This project skips the Windows VM layer and runs the server stack directly on a Linux host.

## Current state (2026-05-19) — IMPLEMENTED & VALIDATED

The implementation is complete. `./build.sh` produces the image; a single
`docker run` (see README.md / docker-compose.yml) boots the whole cluster
unattended. Validated: cold boot reaches 4 operators `2/2 Running` in ~75s, and
a full BattleGroup world (Postgres, RabbitMQ ×2, gateway, director, text-router,
filebrowser, and the Unreal `seabass-server` game pods) reaches `Healthy`. The
Unreal dedicated server runs as a plain Linux container — no GPU, no Xvfb.

Build/run path: `Dockerfile` → `image/entrypoint.sh` → `image/lib/install.sh`
(operators) → `image/lib/create-world.sh` (BattleGroup CR). Manifests live in
`image/manifests/`. Research trail in `extracted/` (git-ignored).

Not done: publishing the image to a registry (needs the owner's call + creds).
The only thing not testable in-house is a real client login — that needs a
genuine Funcom self-hosting token and the game client.

When working in this repo, key gotchas already solved (don't regress them):
- k3s-in-Docker needs `--privileged` + `--cgroupns=host` (cgroup v2 hosts).
- k3s needs a stable `--node-name` (not the container ID) or it panics on
  CSINode init after a container recreate.
- `kubectl apply` of `battlegroups` CRD / the BattleGroup CR must be
  `--server-side` (the object exceeds the 256 KiB last-applied annotation cap).
- The BattleGroup CR apply must wait for operator webhooks to be Available.
- `producer | head -c N` under `set -o pipefail` aborts on SIGPIPE — avoid it.
- `gcr.io/kubebuilder/kube-rbac-proxy` is retired; we use `quay.io/brancz/...`.
- `steamcmd` must be a wrapper script that execs `/opt/steamcmd/steamcmd.sh`,
  NOT a symlink: `steamcmd.sh` resolves `linux32/` via `dirname "$0"` with no
  `realpath`, so a symlink makes it look beside the symlink and fail.
- steamcmd `app_update` intermittently fails with `(Missing configuration)` —
  a transient Steam depot-config fetch failure, not auth/disk/app-id. It clears
  on retry, so `entrypoint.sh:steamcmd_update` retries 5× before giving up.
- The seabass-server game pods advertise their client-facing connect address
  from the k3s node's `ExternalIP` (upstream `run.sh:fetch_external_node_address`),
  NOT from `HOST_DATACENTER_IP_ADDRESS`. `entrypoint.sh` passes
  `--node-external-ip ${EXTERNAL_IP}` so clients get a routable address — but
  k3s's apiserver `--advertise-address` *defaults to the node ExternalIP*, which
  then poisons the in-cluster `kubernetes` Service (10.43.0.1): pods get
  `connection refused` to the apiserver and every controller crash-loops. So
  `--node-external-ip` MUST be paired with an explicit `--advertise-address`
  pinned to the container's internal IP. entrypoint.sh couples the two.
- The `sudo` shim must apply leading `VAR=value` args as real environment
  assignments (not exec them) — `battlegroup.sh edit` calls `sudo KUBE_EDITOR=...`.
- k3s's API server answers `/readyz` seconds before its bundled containerd is
  ready; on a warm restart the gap reliably breaks `install.sh`'s `ctr import`
  with connection-refused. `wait_for_k3s_ready` must wait for containerd too.
- A full k3s cluster exhausts the host's `fs.inotify.max_user_instances`
  (Unraid's default is far too low); Go controllers then crash-loop with
  "failed to create fsnotify watcher: too many open files". `entrypoint.sh`
  raises the limit on boot — the privileged container can write host sysctls.

## Critical finding from upstream inspection

**The self-hosted server is already Linux-native.** It is *not* a Windows game server. The shipped distribution at `~/.steam/debian-installation/steamapps/common/Dune Awakening Self-Hosted Server/` is a **k3s (lightweight Kubernetes) deployment** composed of pre-built **Linux/amd64** OCI container images. The "Windows required" wording in the official docs reflects only the launcher and the host-OS expectations of their Hyper-V VM (Alpine Linux running `rc-service` / OpenRC). On a native Linux host, the VM intermediary is unnecessary.

### Evidence (all in the Steam install dir)

- `images/battlegroup/server.tar` (4.2 GB) — `architecture: amd64`, `os: linux`, `Cmd: /home/dune/run.sh`, base label `org.opencontainers.image.version: 24.04` (Ubuntu 24.04).
- `images/battlegroup/server-gateway.tar` — Linux, Python: `python -m service -c /Tools/Battlegroups/GatewayService/service/configs/service.conf`.
- `images/battlegroup/server-bg-director.tar` — Linux native binary `./Director`.
- `images/battlegroup/server-text-router.tar` — Linux native binary `./TextRouter`.
- `images/battlegroup/server-rabbitmq.tar` — stock-ish `rabbitmq-server` with management/auth_backend_http/prometheus.
- `images/battlegroup/server-db-utils.tar` — Python tooling.
- `images/operators/{battlegroup,database,server,utilities}-operator.tar` — Kubernetes controller-manager pods (operator-framework style), version `v1.5.0`.
- `images/prerequisites/` — coredns, cert-manager (controller/webhook/cainjector), local-path-provisioner, metrics-server, igw-postgres (`17.4-alpine-fc-13`).
- `scripts/setup/k3s.sh` — literally runs `sudo rc-service k3s start`, then `sudo ctr -n k8s.io images import` per tarball, then `kubectl apply` against the cluster.
- All CRDs are `apiVersion: igw.funcom.com/v1` (BattleGroup, ServerSet, ServerGroup, ServerGateway, DatabaseDeployment, Database, TextRouter, FileBrowser, FileOverlay, CachedFileOverlay, BattleGroupStats, ServerStats, ServerSetScale, ServerRestart, DatabaseMigrate, DatabaseOperation).

The Windows launcher's only job is: install Steam → run `setup.sh` inside an Alpine VM → that script bootstraps k3s and imports the same Linux images we have on disk. We can replicate that on bare Linux.

## Goals (in priority order)

1. **Linux-native execution.** Run the upstream Linux/amd64 containers as-is on a Linux host. **Wine is explicitly NOT needed and must NOT be introduced.**
2. **Docker-only host footprint.** **Nothing runs bare-metal on the host.** The only host-level dependency is Docker itself. No `apt install k3s`, no `systemctl enable`, no host-level steamcmd, no host-level kubectl. All of k3s, containerd, steamcmd, kubectl, the operators, and the workload pods live inside our one container (and the k3s-managed nested containers it spawns). The host stays pristine and the entire deployment is reversible with `docker rm`.
3. **Single-image distribution.** The end-user-facing deliverable is **one Docker image** that runs with `docker run` / `docker compose up` / a one-click Unraid Community Apps template. Reference UX: [ich777/docker-steamcmd-server](https://github.com/ich777/docker-steamcmd-server) — point at a volume, set a few env vars, expose the game port, done.
4. **One-command build.** The project ships a single top-level **`build.sh`** that produces the deployable image. No multi-stage human ceremony. `./build.sh && docker run …` is the whole developer loop.
5. **Idempotent, reproducible bring-up.** Running the container with the same volumes must converge to the same state, not duplicate or corrupt resources. Re-pulling the image, killing the container, and starting it again must Just Work.
6. **Fully reconstructable from upstream.** When Funcom ships an update, the running container detects it (via steamcmd update inside the container) and rolls the workloads — no image rebuild required for content updates. The image rebuild is reserved for changes to *our* orchestration layer.
7. **Minimal divergence from upstream Funcom orchestration.** Reuse upstream YAML templates, CRDs, operators, and image tarballs. We package the runtime around them; we do not replace them. Where upstream's bash scripts assume Alpine/OpenRC paths (`rc-service`, `/home/dune/.dune/...`), we adapt by environment, not by editing the upstream files in place.
8. **Single-host POC first.** Multi-node clustering is out of scope until single-host parity is proven.

## Non-goals

- Running the **game client** on Linux (the user already plays via Proton; not in scope here).
- Modding, gameplay tweaks, or any modifications to the seabass-server image contents.
- Hosting the server without a valid Funcom Live Services (FLS) self-hosting token — auth still flows through Funcom, this project does not bypass it.
- Anything that requires uploading Funcom-proprietary images to a public registry.
- Multi-tenant / public commercial hosting service.
- Wine, Proton, qemu-x86_64-windows, or any Windows compatibility layer.

## Key constants

- **Steam App ID for the self-hosted server:** `4754530`. Used by `steamcmd +app_update 4754530`. Anonymous login works — no Steam account needed for the download.
- **Operator version pin (current):** `v1.5.0` (from `images/operators/version.txt`).
- **Battlegroup image tag (current):** `1963158-0-shipping` (from `images/battlegroup/version.txt`).
- **Image registry referenced in manifests:** `registry.funcom.com/funcom/self-hosting/` — we do **not** pull from here; we sideload tarballs.
- **Public client ingress ports:** TCP `31982` (game RabbitMQ NodePort, AMQP/TLS) **and** UDP `7777-7810` (game-server traffic — each map server uses `hostNetwork` and binds UDP `7776 + PartitionIndex`). Both must be published by Docker and forwarded on the user's router. Matches Funcom's official port guidance.

## Key constraints and invariants

- **Source of truth:** `~/.steam/debian-installation/steamapps/common/Dune Awakening Self-Hosted Server/` (subdir `scripts/` for setup + `images/` for tarballs). Configurable via env var when the install path differs.
- **Image identity:** Tarballs are loaded by their embedded `RepoTags` (e.g. `registry.funcom.com/funcom/self-hosting/seabass-server:1963158-0-shipping`). CRDs and templates reference these exact names. Do not retag.
- **Versioning:** `images/battlegroup/version.txt` (e.g. `1963158-0-shipping`) and `images/operators/version.txt` (e.g. `v1.5.0`) are the upgrade signal. Any update flow must consult these.
- **Required user secrets:**
  - `FLS_SECRET` — a JWT obtained from the user's Dune account page. Decoded payload's `HostId` becomes the world ID prefix (`sh-<HostId>-...`).
  - `RMQ_SECRET` — generated locally (`openssl rand 64 | base64`).
  - Postgres super + dune passwords — generated locally.
- **Networking surface:**
  - Game RabbitMQ exposed via Kubernetes NodePort `31982/tcp` (AMQP/TLS).
  - Game-server traffic on `7777-7810/udp` — the `seabass-server` pods run with
    `hostNetwork: true` and bind UDP `7776 + PartitionIndex` directly on the
    container's interface (no Service/NodePort involved). Docker must publish
    the whole range with `-p 7777-7810:7777-7810/udp`.
  - `hostNetwork` pods (game servers, postgres, filebrowser) share the dunedocks
    container's network namespace — their pod IP is the container's docker IP.
  - All other intra-cluster traffic stays inside k3s.
  - World template includes `HOST_DATACENTER_IP_ADDRESS=127.0.0.1` placeholder — replaced with the host's external IP (env `EXTERNAL_IP`) at install time.
- **Resource ceiling (single battlegroup, defaults):** ~12–15 GiB RAM is the floor (Survival_1 is 12Gi, DeepDesert_1 is 15Gi, both `replicas: 1` or scaled on demand). Many maps default to `replicas: 0`. Disk: 4.2 GB for server image alone, plus PVCs.
- **CPU requirement:** Funcom requires **AVX2**. The `seabass-server` Unreal binary SIGILLs without it. `entrypoint.sh:check_cpu_avx2` verifies this before doing any work and aborts with a clear message; `SKIP_CPU_CHECK=true` overrides (escape hatch for masked hypervisor flags).
- **Server password / battlegroup-wide settings:** Funcom's `scripts/setup/config/User{Game,Engine}.ini` hold battlegroup-wide gameplay config; `UserEngine.ini [ConsoleVariables] Bgd.ServerLoginPassword` is the join password (commented out by default = open server). `create-world.sh:apply_usersettings` copies these into the world's `Saved/UserSettings` via the filebrowser pod (mirrors upstream `battlegroup.sh apply-default-usersettings`), injecting `SERVER_PASSWORD` / `SERVER_DISPLAY_NAME`. Runs once per world, gated by `/data/world/.usersettings-applied`.
- **Container runtime expectation:** k3s ships with containerd and uses `ctr -n k8s.io images import` for sideloading. We must preserve this image-loading path (or an equivalent that places images into the same containerd namespace the kubelet uses).
- **Kubelet tweaks upstream applies** (`scripts/setup/templates/kubelet-config.yaml`): `failSwapOn: false`, `memorySwap.swapBehavior: LimitedSwap`, relaxed image GC, `systemReserved.memory: 2Gi`. Carry these forward.
- **The upstream scripts assume Alpine + OpenRC + a `dune` user + `/home/dune/.dune/`.** We do not need to recreate any of that — we only need to reproduce the *effects* (k3s up, images imported, CRDs applied, secrets populated, world CR created).

## Architecture at a glance

```
  ┌─────────────────────────────────────────────────────────────────┐
  │  Linux host  (single-node k3s, native, no VM)                   │
  │                                                                 │
  │  k3s control plane  ─┬─ kube-system     coredns, metrics, lpp   │
  │                       ├─ cert-manager   (controller/webhook/ca) │
  │                       ├─ funcom-operators                       │
  │                       │     battlegroup-operator                │
  │                       │     database-operator                   │
  │                       │     server-operator                     │
  │                       │     utilities-operator                  │
  │                       │                                         │
  │                       └─ funcom-seabass-<world>                 │
  │                             BattleGroup CR (world spec)         │
  │                               ├─ igw-postgres (StatefulSet)     │
  │                               ├─ rabbitmq (game + admin)        │
  │                               ├─ server-gateway                 │
  │                               ├─ bg-director                    │
  │                               ├─ text-router                    │
  │                               ├─ seabass-server (per map)       │
  │                               └─ filebrowser                    │
  └─────────────────────────────────────────────────────────────────┘
                                  ▲
                                  │  NodePort 31982/tcp (AMQP TLS)
                                  ▼
                         Game clients (and Funcom FLS for auth)
```

## Repository layout (planned)

- `CLAUDE.md` — this file.
- `POC_PLAN.md` — phased validation plan (see `dunedocks/POC_PLAN.md`).
- `scripts/` — our wrapper scripts that consume an upstream Steam-download directory and bring the stack up idempotently.
- `overlays/` — kustomize-style patches we apply on top of upstream YAML (host IP injection, FLS secret materialization, NodePort overrides). **No fork of upstream YAML — only patches applied at apply time.**
- `compose/` (optional, exploratory) — if we ever try a docker-compose path that bypasses k3s entirely, it lives here.
- `images/` — empty. We never vendor the upstream tarballs; we read them from the Steam install at runtime.

## Working agreements

- Treat the Steam install dir as **read-only**. Never edit upstream scripts in-place. Read them, copy values out, generate our own artifacts.
- Every state-mutating script must be safely re-runnable. Use `kubectl apply` (not `create`), idempotent image imports, and detect-then-act for installs.
- Prefer the **upstream image tarballs** over re-pulling from any registry. We don't have credentials to `registry.funcom.com` and shouldn't need them.
- Anywhere upstream references `/home/dune/.dune/download` as the canonical "downloaded distribution" path, translate it to the actual Steam install path on this host (env-configurable, defaulting to the known Steam path).
- Log every external dependency hit (Funcom FLS, NTP, Steam) so we can audit network surface.
