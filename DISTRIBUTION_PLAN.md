# dunedocks — Distribution Plan: From k3s manifests to one Docker image

## End-state we're aiming at

A user on Unraid (or any Docker-capable Linux host) opens Community Apps, searches for "Dune Awakening Server," clicks Install, fills in:

- a host volume for the steam-downloaded server files,
- a host volume for world saves / postgres data,
- their FLS self-hosting token (JWT from the Dune account page),
- a world name + region,
- forwards TCP **31982** and UDP **7777-7810** through their router,

and clicks Apply. A single container starts, downloads/updates the server, brings up the stack, and players can connect.

That's the entire UX contract. Everything below is in service of it.

## The packaging question, decided

We have two technical paths to "one Docker image":

### Option A — k3s-in-Docker (chosen)

Build a Docker image based on `rancher/k3s` (or an Alpine + k3s install) plus:
- `steamcmd` for downloading / updating Funcom's distribution,
- our bootstrap scripts that translate env vars → BattleGroup CR,
- the upstream image-loading and CRD-applying logic adapted from `setup/k3s.sh` and friends.

When the container starts, k3s boots **inside** the container, the steamcmd-downloaded tarballs get sideloaded into k3s's containerd, operators reconcile a BattleGroup CR rendered from env vars, the game-server pods come up. From the host's point of view, there's still just one container with one port exposed.

**Pros**
- Reuses Funcom's entire orchestration unchanged: operators, CRDs, world template, scaling logic. Zero reverse-engineering of Funcom's controller code.
- Survives Funcom updates almost for free — they ship new tarballs + a new `version.txt`, our update flow already handles that.
- Matches Funcom's own architecture, so any future ops doc they release applies to us too.

**Cons**
- Requires `--privileged` (or a precise set of capabilities + cgroup mounts) on the host. Unraid users are already comfortable with this; bare Docker users will see a `privileged: true` line in compose and either accept it or move on.
- Image is large (~5 GB once tarballs are loaded; before that, ~500 MB).
- k3s adds ~300 MB RAM overhead vs. plain containers.

### Option B — docker-compose, no k3s (rejected for now)

Strip the k3s layer entirely. Each Funcom container (server, gateway, rmq, director, text-router, postgres) becomes a plain Docker service in compose.

**Why rejected:** the four Funcom operators (`battlegroup-operator`, `database-operator`, `server-operator`, `utilities-operator`) do non-trivial work — dynamic server scaling per map, postgres schema migrations, per-map config generation, instance lifecycle, secret materialization. Replacing them means reimplementing their behavior, which:
- breaks every time Funcom updates an operator,
- is a project unto itself, not a packaging effort,
- has no upside the user can feel (they don't care whether k3s is involved).

We may revisit this once we deeply understand operator behavior, but it is not the v1 path.

## Image contract (the user-facing spec)

```
docker run -d \
  --name dune-awakening-server \
  --privileged --cgroupns=host \
  -v /mnt/user/appdata/dune/steam:/data/steam \
  -v /mnt/user/appdata/dune/k3s:/data/k3s \
  -v /mnt/user/appdata/dune/world:/data/world \
  -e FLS_TOKEN="eyJhbGciOi..." \
  -e WORLD_NAME="My Sietch" \
  -e WORLD_REGION="North America" \
  -e EXTERNAL_IP="auto" \
  -p 31982:31982/tcp \
  -p 7777-7810:7777-7810/udp \
  dunedocks/dune-awakening-server:latest
```

### Env vars

| Name              | Required | Default       | Meaning                                                 |
|-------------------|----------|---------------|---------------------------------------------------------|
| `FLS_TOKEN`       | yes      | —             | JWT from Dune account page, self-hosting token.         |
| `WORLD_NAME`      | yes      | —             | Display name, ≤50 chars.                                |
| `WORLD_REGION`    | yes      | —             | One of: Asia, Europe, North America, Oceania, South America. |
| `EXTERNAL_IP`     | no       | `auto`        | Public IP for clients. `auto` resolves via STUN-ish lookup. |
| `STEAM_APP_ID`    | no       | `4754530`     | Override for testing.                                   |
| `RMQ_NODEPORT`    | no       | `31982`       | If user must remap the public AMQP port.                |
| `UPDATE_ON_START` | no       | `true`        | Re-run steamcmd update on every container start.        |
| `MEMORY_PROFILE`  | no       | `default`     | `default`/`minimal`/`full` — gate which optional maps boot. |

### Volumes

| Path inside container | Purpose                                                                |
|-----------------------|------------------------------------------------------------------------|
| `/data/steam`         | steamcmd-downloaded Funcom distribution (the `scripts/` + `images/` tree). Survives container restarts so we don't re-download 4+ GB every time. |
| `/data/k3s`           | k3s state: etcd, containerd image cache, server certs.                 |
| `/data/world`         | World saves: postgres data, server PVC contents.                       |

### Ports

- **31982/tcp** — game RabbitMQ (AMQP/TLS), a Kubernetes NodePort.
- **7777-7810/udp** — game-server traffic. The `seabass-server` pods run with
  `hostNetwork: true` and bind UDP `7776 + PartitionIndex` on the container
  interface; published as a Docker port range. Matches Funcom's official
  port guidance (7777-7810 UDP + 31982 TCP).
- Both must be reachable from the internet (router port-forward) for outside
  players to connect.
- (optional) management/admin ports for filebrowser, RMQ management UI — only exposed if the user explicitly maps them.

## Boot sequence inside the container

```
1. entrypoint.sh starts
2. ensure /data/{steam,k3s,world} exist with right perms
3. if UPDATE_ON_START or /data/steam empty:
     run steamcmd +login anonymous +force_install_dir /data/steam +app_update 4754530 validate +quit
4. read /data/steam/images/battlegroup/version.txt → BATTLEGROUP_VERSION
   read /data/steam/images/operators/version.txt   → OPERATOR_VERSION
5. start k3s server (in this container, foreground-friendly mode)
6. wait for /run/k3s/containerd/containerd.sock + node Ready
7. ctr -n k8s.io images import each tarball in /data/steam/images/{prerequisites,operators,battlegroup}/*.tar
   (skip imports if the image is already present at the same digest)
8. apply prerequisite Deployments (coredns, cert-manager, local-path-provisioner, metrics-server)
   — open question: is this auto-deployed by k3s manifests or do we apply it?
9. apply CRDs from /data/steam/images/operators/crds/
10. apply operator Deployments + scale to 1
    — open question (P3 in POC_PLAN): where is the initial deployment manifest?
11. render world-template.yaml using FLS_TOKEN, WORLD_NAME, WORLD_REGION, EXTERNAL_IP, generated RMQ + postgres passwords (read from /data/world/secrets if present, otherwise generate + persist).
12. kubectl apply -n funcom-seabass-<world> the rendered manifests
13. kubectl patch battlegroup ... spec.stop=false to actually start the game servers
14. exec tail -F on the k3s log and the per-battlegroup operator events, so docker logs shows useful output
```

If any step fails, exit non-zero so Docker's restart policy retries.

## Image build pipeline

```
FROM rancher/k3s:v1.30.x AS k3s
FROM debian:stable-slim    # or alpine if size matters more than libc

# Layer 1: runtime deps
RUN apt-get update && apt-get install -y --no-install-recommends \
      lib32gcc-s1 ca-certificates jq curl tar openssl \
      iptables ipset conntrack socat && rm -rf /var/lib/apt/lists/*

# Layer 2: steamcmd
RUN useradd -m steam && \
    curl -fsSL https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz \
    | tar xz -C /opt/steamcmd

# Layer 3: k3s
COPY --from=k3s /bin/k3s /usr/local/bin/k3s

# Layer 4: kubectl wrapper (k3s already provides it via `k3s kubectl`)

# Layer 5: our orchestration scripts
COPY scripts/   /opt/dunedocks/scripts/
COPY templates/ /opt/dunedocks/templates/

ENTRYPOINT ["/opt/dunedocks/scripts/entrypoint.sh"]
```

We do **not** bake the Funcom tarballs into the image. The image stays small (~500 MB) and works for any version of the Funcom server. Steamcmd populates `/data/steam` at first run.

## Update flow

We follow the standard Unraid/steamcmd-container convention: **a regular container restart is the update mechanism.** Users set Unraid to restart the container on a schedule (e.g. nightly at 4am) and that's their update strategy. This matches the UX of `ich777/docker-steamcmd-server` and the rest of the steamcmd-based catalog.

There are two update axes the entrypoint handles, both triggered automatically by a boot:

### Axis 1 — Funcom content updates (new server tarballs)

On every boot, if `UPDATE_ON_START=true` (the default), the entrypoint runs:

```
steamcmd +set_spew_level 1 1 +force_install_dir /data/steam \
         +login anonymous +app_update 4754530 validate +logoff +quit
```

steamcmd compares the local manifest GID against Steam's current manifest and:
- If unchanged: returns in ~30s without re-downloading anything.
- If changed: downloads only the modified chunks (incremental), then `validate` re-hashes the install.

After the steamcmd step, the entrypoint compares the on-disk `version.txt` files against what's currently deployed:

- **Operator version** (`/data/steam/images/operators/version.txt`, e.g. `v1.5.0`) → if it differs from the image tag on the running `*-controller-manager` Deployments, `ctr import` the new operator tarballs, `kubectl replace` the CRDs, and `kubectl set image` the operators. Mirrors upstream `operator.sh update_operators`.
- **Battlegroup version** (`/data/steam/images/battlegroup/version.txt`, e.g. `1963158-0-shipping`) → if it differs from the BattleGroup CR's image refs, `ctr import` the new battlegroup tarballs, then `kubectl patch battlegroup` to the new tag. The operators do a rolling restart of the affected pods. Mirrors upstream `battlegroup.sh update-from-downloads`.

After this sequence, `kubectl get pods -A` will show whatever rolls are in progress. Once they finish, the new build is live.

### Axis 2 — dunedocks image updates (our orchestration layer)

When we ship `ghcr.io/<owner>/dunedocks:v0.2.0`, the user pulls the new image and recreates the container. The volumes (`/data/steam`, `/data/k3s`, `/data/world`) persist; the new entrypoint reconciles whatever it finds. No data loss, no re-download (the steam volume is intact), no re-import (the k3s containerd store is intact).

### Persistence guarantees that make this fast

| Volume        | What's inside                                     | Why it matters at boot                                      |
|---------------|---------------------------------------------------|-------------------------------------------------------------|
| `/data/steam` | Funcom's scripts + tarballs as downloaded by steamcmd | Skip re-download if version unchanged                       |
| `/data/k3s`   | k3s state: etcd, **containerd image store**, certs | Skip re-import of 4+ GB tarballs if version unchanged       |
| `/data/world` | Postgres data, world saves (PVCs backed by `local-path`) | Game state survives every kind of restart and image roll  |

A "nothing changed" boot is dominated by k3s warm-up (~10–30s) plus the steamcmd hash check (~30s). A "Funcom shipped an update" boot adds whatever the download + roll takes.

### Edge cases the entrypoint must handle

1. **Steam unreachable / offline boot.** Log a warning, skip the steamcmd step, proceed with whatever is in `/data/steam`. The container always boots; updates are best-effort. Matches ich777's behavior.
2. **Mid-download crash.** steamcmd's next-boot `validate` re-hashes and repairs. No manual intervention.
3. **Operator update during world running.** Operators roll first, then any BattleGroup template changes get applied. The world pods are restarted by the operators on their own schedule.
4. **Players online when a roll happens.** They disconnect. Same as official Funcom servers during a content push. We surface this in the README so users schedule restarts during their server's low-population window.
5. **`UPDATE_ON_START=false`.** Skip both the steamcmd check *and* the version-bump rolls. Useful for users who want to pin to a specific version. They can manually `docker exec dune-server battlegroup update` later.

## Build → ship milestones

**Ground rule for every milestone:** nothing runs bare-metal on the host. Docker is the only host-level dependency. Every command we run during development either (a) is `docker build`, (b) is `docker run`, or (c) is `docker exec` into a container we already started. We never `apt install k3s`, never `curl … | sh`, never start a host-level systemd unit. The end-state contract — and the development contract — are the same.

Sequenced so each milestone is independently demoable.

### Implementation status (2026-05-19)

All milestones M0–M8 are **implemented and validated**. A single `docker run`
boots the entire cluster unattended; a fresh-volume cold boot reaches all four
operators `2/2 Running` in ~75s, and a full BattleGroup world (Postgres,
RabbitMQ, gateway, director, text-router, and the Unreal `seabass-server` game
pods) reaches `Healthy`. What's in the repo:

- `Dockerfile` — debian-slim + pinned k3s `v1.34.5+k3s1` + steamcmd + tooling,
  `HEALTHCHECK`, `sudo` shim, `battlegroup` CLI passthrough.
- `build.sh` — the one-command build.
- `image/entrypoint.sh` — k3s lifecycle, steamcmd update, install, world
  creation, SIGTERM-clean shutdown.
- `image/lib/install.sh` — CRDs, cert-manager, operators; idempotent; waits
  for operator readiness; reconciles operator image version from `version.txt`.
- `image/lib/create-world.sh` — generates + persists secrets, renders the
  world template from env vars, applies the BattleGroup CR (with webhook-race
  retry), starts it.
- `image/lib/healthcheck.sh` — k3s `/readyz` probe.
- `image/manifests/` — scheduler config, cert-manager v1.8.0, and the Funcom
  operator stack (extracted from the VHDX kine DB).
- `docker-compose.yml`, `README.md`, `unraid/dune-awakening-server.xml`.

Remaining before a public release: publish the image to GHCR (M6) and swap the
`:dev` tag for a versioned one; otherwise feature-complete.

### M0 — Feasibility lock-in ✅
Confirmed Linux-native images, harvested operator/scheduler manifests from Funcom's Windows-depot VHDX without ever running their installer. See `dunedocks/extracted/`.

### M1 — k3s-in-Docker bring-up (interactive)
Build a *minimal* image (`FROM rancher/k3s:<pinned>` + steamcmd + jq + our extracted manifests). `docker run --privileged` it with the existing Steam Linux download bind-mounted read-only at `/data/steam`. Then `docker exec -it` in and **manually** run the install steps in order:

1. start k3s, wait for the API
2. `ctr -n k8s.io images import` each tarball
3. apply CRDs from `images/operators/crds/`
4. apply our four extracted operator Deployments (with image refs patched to the Funcom registry names + `:v1.5.0` from the Linux depot)
5. write `/etc/rancher/k3s/scheduler.yaml`, restart k3s with the `--kube-scheduler-arg` flag
6. render the world template, apply BattleGroup CR
7. observe convergence

Goal: catch container/privilege/cgroup issues now, while a human is at the keyboard. Each command that works gets cherry-picked into the entrypoint in M2.

### M2 — `entrypoint.sh` v0
Codify M1's working command sequence into an entrypoint inside the image. Idempotent: `docker stop && docker start` returns to the same state. No env-var contract yet; values hard-coded.

### M3 — Env-var contract + secret generation
Parameterize via `FLS_TOKEN`, `WORLD_NAME`, `WORLD_REGION`, `EXTERNAL_IP`. Render world template at boot. Generate postgres + RMQ passwords on first boot, persist them under `/data/world/secrets/`, reuse on subsequent boots.

### M4 — steamcmd inside the container
Drop the bind-mount assumption. With `/data/steam` empty on first boot, the container's own steamcmd downloads the Linux depot (app 4754530, ~5 GB) to `/data/steam`. Re-runs are no-ops unless a new build exists upstream. Validate the update flow end-to-end: change `version.txt` to simulate an upstream release, restart, watch the operators get re-pinned and a rolling update happen.

### M5 — `build.sh` finalization
The single top-level build script must:
- be the *only* command needed to produce the deployable image (besides cloning the repo)
- run on any host that has Docker
- not depend on any tool we haven't already declared in the project
- write the image tag and a copy-pasteable `docker run` line to stdout on success
- support `IMAGE_NAME` and `IMAGE_TAG` env overrides

It is a shell script, not a Makefile or Taskfile. Goal is "obvious to a stranger reading the repo top-down."

### M6 — Publish image + docker-compose example
Push `ghcr.io/<owner>/dunedocks:v0.1.0`. README ships a `docker-compose.yml` that runs the image with the right volumes/ports/env. GHCR is chosen because (a) it's free, (b) it's already private-by-default which is useful if we hit any Funcom redistribution edge cases, and (c) Unraid users are comfortable pulling from it.

### M7 — Unraid Community Apps template
Author the XML template. Fields map 1:1 to our env vars. Volume mappings default to `/mnt/user/appdata/dune/{steam,k3s,world}`. Test on a real Unraid box.

### M8 — Polish
Healthcheck (querying BattleGroup ready state). Graceful SIGTERM (clean k3s shutdown, drain pods). Backup CLI passthrough (`docker exec dune-server battlegroup backup`). Structured log forwarding to host stdout so Unraid's UI sees useful output.

## What the final repo looks like

```
dunedocks/
├── CLAUDE.md
├── DISTRIBUTION_PLAN.md
├── POC_PLAN.md
├── README.md                   # user-facing: docker-compose + Unraid
├── build.sh                    # M5 deliverable; the one-command build
├── Dockerfile
├── docker-compose.yml          # example, not the install path
├── unraid/
│   └── dune-awakening-server.xml   # Community Apps template
├── image/
│   ├── entrypoint.sh
│   ├── lib/                    # bash helpers (image-import, manifest-apply, etc.)
│   ├── manifests/              # our operator Deployments (yaml), scheduler.yaml
│   └── templates/              # world template + secret templates we render at runtime
└── extracted/                  # research artifacts from the VHDX harvest —
                                # git-ignored (large, and contains a slice of
                                # Funcom's VHDX we should not redistribute)
```

`image/manifests/` (the small derived YAML the build needs) IS committed;
`extracted/` (the raw VHDX dump it was derived from) is not. The regen scripts
in `scripts/` re-derive `image/manifests/` from a fresh `extracted/` if a future
Funcom VHDX needs re-harvesting.

The user's path is `git clone … && ./build.sh && docker run …`. That's it.

## Blockers resolved by VHDX harvest

We pulled Funcom's Windows depot (`4754531`, ~1.1 GB) via `steamcmd` with `@sSteamCmdForcePlatformType windows`. The depot contains a pre-built **Alpine 3.23 + k3s 1.34.5 VHDX** (`dune-server.vhdx`, 1 GB compressed). Without mounting it, raw grep + balanced-brace JSON extraction recovered everything we were missing from the VHDX's embedded etcd data. Artifacts saved under `dunedocks/extracted/`.

### Resolved: operator Deployment manifests

All four extracted intact (`battlegroup`, `database`, `server`, `utilities`). They share a near-identical shape (Kubebuilder/operator-sdk scaffold):

- `replicas: 0` initially — Funcom's `operator.sh` scales them to 1 only after first-time setup.
- Two containers: `manager` (the operator, running `/app/operator`) + `kube-rbac-proxy` sidecar on port 8443.
- Manager listens on port 9443 (webhook), 8081 (healthz/readyz). Memory limit 4Gi, CPU request 2.
- Image refs in the VHDX are pinned at **`local/funcom/igw-k8s-<op>-operator:v1.3.0`** — *not* the `registry.funcom.com/...:v1.5.0` we have in Steam. The `local/funcom/` prefix is what Funcom uses internally; their `operator.sh` retags to the Steam-shipped `registry.funcom.com/...` namespace via `kubectl set image` on first install.
- Webhook TLS from secret `<op>operator-webhook-server-cert` — created by cert-manager, which is shipped as a prerequisite tarball.
- `nodeSelector: node.funcom.com/workload: infrastructure` + tolerations for `node.funcom.com/infrastructure` and `node-role.kubernetes.io/master`. On our single-node Docker build these can be stripped via patch — the pod has no other node to land on. (Investigation note: we couldn't find where Funcom applies the `node.funcom.com/workload` label in their VM — it doesn't appear in k3s server args or in any script we found. Either a setup step we missed, or in practice the operators tolerate Pending and reconcile anyway. Stripping is safer than chasing.)
- One subtle Funcom-specific arg in battlegroup-operator: `--cfo-taints-ignore=node.kubernetes.io/unschedulable,node.funcom.com/new` — keep it as-is, it's idempotent.

### Resolved: `memory-focused-scheduler`

It is **not a separate Deployment**. It's k3s's built-in `kube-scheduler` started with `--kube-scheduler-arg=config=/etc/rancher/k3s/scheduler.yaml`. The config (saved to `dunedocks/extracted/scheduler.yaml`) is 11 lines:

```yaml
apiVersion: kubescheduler.config.k8s.io/v1
kind: KubeSchedulerConfiguration
clientConnection:
  kubeconfig: /var/lib/rancher/k3s/server/cred/scheduler.kubeconfig
profiles:
  - schedulerName: default-scheduler
  - schedulerName: memory-focused-scheduler
    plugins:
      score:
        enabled:
        - name: NodeResourcesFit
          weight: 2
```

Two profiles: the default one and one extra named `memory-focused-scheduler` that just amps the `NodeResourcesFit` scorer weight to 2. On single-node it does nothing observable — the binding decision is fixed. We ship the file as-is so existing pod specs Just Work; **no need to strip `schedulerName:` from the world template anymore**.

### Other intel from the VHDX

- **k3s server args** Funcom uses (so we match):
  ```
  server
    --kubelet-arg eviction-hard=memory.available<100Mi,nodefs.available<1%,nodefs.inodesFree<1%,imagefs.available<1%,imagefs.inodesFree<1%
    --kubelet-arg image-gc-high-threshold=99
    --kubelet-arg image-gc-low-threshold=98
    --disable traefik
    --tls-san <ip> --tls-san 127.0.0.1
    --node-external-ip <ip> --node-ip <ip> --advertise-address <ip>
    --kube-scheduler-arg=config=/etc/rancher/k3s/scheduler.yaml
  ```
- **k3s version:** `1.34.5+k3s1` / **containerd:** `2.1.5-k3s1`. Pin these in our image.
- **Pod CIDR:** `10.42.1.0/24` (k3s default).
- **OS:** Alpine Linux v3.23, kernel `6.18.16-0-virt`.
- **The Windows install flow** is captured in `/tmp/dune-windows/battlegroup-management/initial-setup.ps1`: Hyper-V VM import → resize VHDX to 100 GB → ask user for memory (10/20/30/40 GB) → start VM → SSH in as `dune@<ip>` with default password `dune` → rotate SSH key → force password change → write external IP to `/home/dune/.dune/settings.conf` → upload `bootstrap/setup` → exec it → which runs `growpart`/`pvresize`/`lvextend`/`resize2fs`, then `steamcmd app_update 4754530`, then upstream `setup.sh`.
- **Bootstrap setup script** (`bootstrap/setup`): just `growpart /dev/sda 2 && pvresize /dev/sda2 && lvextend -l +100%FREE /dev/mapper/vg0-lv_root && resize2fs ...`. Irrelevant for our Docker build (we use Docker volumes, not LVM).
- **Ports the Windows menu exposes** (so we know what to surface): `18888` filebrowser, `11717` director (NodePort, discovered at runtime), AMQP `31982`.

## Remaining open risks

1. **`node.funcom.com/workload` label provenance** — unknown. Our mitigation: strip `nodeSelector` and `tolerations` from operator Deployments at apply time. Single-node, single choice — no scheduling ambiguity.
2. **Privileged container requirement** — to run k3s inside Docker we will need `--privileged` (or a precise capability set + cgroup mounts). Unraid users accept this; document loudly.
3. **Memory headroom** — Survival_1 alone is 12 GiB. Document a 16 GiB minimum.
4. **Unreal dedicated server graphical requirement** — unknown until M5 (first game-server pod boot). If yes, Xvfb/EGL stub goes in base image.
5. **Funcom's TOS for redistribution** — we keep all Funcom binaries in user-side volumes (steamcmd-downloaded). Our image carries only orchestration scripts + k3s + the four reconstructed operator manifests + scheduler.yaml. Re-confirm before publishing.
3. **Privileged container requirement** — verify the minimum-viable capability set if we can avoid `--privileged`. Realistically, k3s wants `SYS_ADMIN`, mounts cgroups, and creates network namespaces. Full privileged is the path of least resistance for v1.
4. **Memory headroom** — Survival_1 alone needs 12 GiB. Document a 16 GiB minimum loudly. Unraid users with 8 GiB will hit OOM and blame us.
5. **GPU / Vulkan surface needed by Unreal dedicated server?** — Won't know until we see the game-server pod actually start. If yes, Xvfb / EGL stub goes in the base image.
6. **Funcom's TOS** — distributing a Docker image that runs *their* binaries (pulled from Steam by the end user) is fine. Distributing an image with their tarballs baked in is not. Our design keeps Funcom assets in user-side volumes, not in our image. Re-confirm before M6.
7. **k3s upgrades** — pinning k3s to a known-good version. Major Kubernetes version skew between our k3s and what Funcom's operators expect could break things. Funcom's manifests show no obvious lower bound, but their VM probably runs a specific k3s.

## What we are NOT promising in v1

- Multi-world hosting from one container (one container = one battlegroup).
- Web UI (filebrowser is exposed if the user opts in, but no custom dashboard).
- Mod support.
- Cross-arch (we ship amd64 only; the upstream binaries are amd64-only anyway).
- Hot-reloading config without a restart.

These can be considered later, but each one adds 10× UX surface and we don't have feedback signal yet.
