# dunedocks

Run a **Dune: Awakening self-hosted server on Linux**, in a single Docker container.

Funcom's official self-hosted server ships as a Windows installer that boots a
Hyper-V VM. Under the hood that VM is just Alpine Linux running **k3s** with a
set of Linux containers. `dunedocks` skips the Windows + Hyper-V layer entirely
and runs that same k3s stack directly inside one Docker container — so it works
on any Docker host, including Unraid.

Nothing about Funcom's server is reimplemented or modified. The container runs
Funcom's own container images and Kubernetes operators, unchanged. dunedocks is
just the packaging.

## Requirements

- A Linux host with Docker, **cgroup v2** (every modern distro), and the ability
  to run a `--privileged` container (k3s needs it).
- A CPU with **AVX2** — a Funcom hard requirement. The container verifies this
  at startup and refuses to boot without it.
- **16 GB RAM minimum.** The "Hagga Basin" map server alone is allotted 12 GB.
  More maps = more RAM; see *Resource use* below.
- ~30 GB free disk for the server files, images and world data.
- A **self-hosting token** from your Dune: Awakening account page.

## Quick start (docker compose)

```bash
git clone <this repo> dunedocks && cd dunedocks
./build.sh                       # builds dunedocks/dune-awakening-server:dev
FLS_TOKEN='eyJ...' WORLD_NAME='My Sietch' WORLD_REGION='North America' \
  docker compose up -d
docker compose logs -f           # watch the ~10-15 min first boot
```

Then forward these ports on your router to this host so players outside your
LAN can connect:

| Port           | Proto | Purpose |
|----------------|-------|---------|
| `31982`        | TCP   | Game RabbitMQ (AMQP/TLS) |
| `7777`-`7810`  | UDP   | Game-server traffic (one port per map server) |

## Quick start (docker run)

```bash
./build.sh
docker run -d --name dune-awakening-server \
  --privileged --cgroupns=host --restart unless-stopped \
  -e FLS_TOKEN='eyJ...' \
  -e WORLD_NAME='My Sietch' \
  -e WORLD_REGION='North America' \
  -p 31982:31982/tcp \
  -p 7777-7810:7777-7810/udp \
  -v dune-steam:/data/steam \
  -v dune-k3s:/data/k3s \
  -v dune-world:/data/world \
  dunedocks/dune-awakening-server:dev
```

## Configuration

| Env var             | Required | Default        | Meaning |
|---------------------|----------|----------------|---------|
| `FLS_TOKEN`         | yes      | —              | Self-hosting JWT from your Dune account page. |
| `WORLD_NAME`        | yes¹     | `My Sietch`    | Display name, ≤ 50 chars. |
| `WORLD_REGION`      | yes¹     | `North America`| `Asia` / `Europe` / `North America` / `Oceania` / `South America`. |
| `EXTERNAL_IP`       | no       | `127.0.0.1`    | Public IP players connect to. Leave unset for LAN-only. |
| `SERVER_PASSWORD`   | no       | — (open)       | Join password for the whole battlegroup. Unset = anyone can join. No `' " \| \` chars. |
| `SERVER_DISPLAY_NAME` | no     | — (game default)| In-game display name shown for every Sietch. |
| `START_BATTLEGROUP` | no       | `true`         | `false` brings up infra (db, queues) but no game-server pods. |
| `UPDATE_ON_START`   | no       | `true`         | Run `steamcmd` update on every boot. |
| `STEAM_APP_ID`      | no       | `4754530`      | Override the Steam app id (testing only). |
| `SKIP_CPU_CHECK`    | no       | `false`        | Skip the AVX2 CPU pre-flight check. Only set if you're sure a hypervisor is masking the flag. |

> **CPU requirement:** Funcom requires **AVX2**. The container checks for it at
> startup and refuses to boot without it — the Unreal game-server binary
> crashes (`SIGILL`) on CPUs that lack AVX2. Practically every desktop/server
> CPU from ~2014 onward has it.

¹ Required only on first boot. After the world is created, name/region are
persisted in `/data/world/.world.env` and reused.

### Private (password-protected) servers

Set `SERVER_PASSWORD` to lock the world — players must enter it to join.
Without it, the server is open to anyone who can reach it.

The password is written into Funcom's `UserEngine.ini` (`Bgd.ServerLoginPassword`)
and applied to the world's `Saved/UserSettings` **once**, on first creation.
To change it afterwards, edit `UserSettings/UserEngine.ini` via the in-cluster
filebrowser, or delete `/data/world/.usersettings-applied` and restart to
re-apply from the env vars. The same one-time mechanism carries the rest of
Funcom's battlegroup-wide defaults (PVP, landclaims, sandworm, multipliers).

### Volumes

| Path          | Contents                                            | Back up? |
|---------------|-----------------------------------------------------|----------|
| `/data/steam` | Funcom server files, downloaded by steamcmd          | no — re-downloadable |
| `/data/k3s`   | k3s state + containerd image cache                   | no — rebuildable |
| `/data/world` | Postgres data, world saves, generated secrets        | **yes**  |

### Ports

| Port          | Proto | Purpose |
|---------------|-------|---------|
| `31982`       | TCP   | Game RabbitMQ (AMQP/TLS). Kubernetes NodePort. |
| `7777`-`7810` | UDP   | Game-server traffic. Each map server runs with `hostNetwork` and binds UDP `7776 + PartitionIndex`; the range covers up to 34 map servers. |

Forward all of them through your router for internet play. These match
Funcom's official port guidance for the self-hosted server.

## Updating

A regular container restart is the update path, same as other steamcmd-based
server containers. On each boot, with `UPDATE_ON_START=true`:

1. `steamcmd` pulls any new Funcom build into `/data/steam`.
2. New container images are imported into k3s.
3. If the operator or battlegroup version changed, the workloads are rolled.

Set Unraid (or a cron'd `docker restart`) to restart the container nightly to
stay current. World data in `/data/world` survives every update.

To update dunedocks itself, pull a new image and recreate the container — the
volumes carry all state across.

## Operating the server

```bash
docker exec dune-awakening-server battlegroup status     # world + per-map status
docker exec dune-awakening-server battlegroup list       # list battlegroups
docker exec dune-awakening-server battlegroup stop       # stop game servers
docker exec dune-awakening-server battlegroup start      # start them again
docker exec dune-awakening-server battlegroup backup     # dump the database
docker exec -it dune-awakening-server kubectl get pods -A   # raw cluster view
```

## Resource use

The world template defines 30 maps. Most ship at `replicas: 0` and only start
on demand. The two that run by default:

| Map          | Memory limit |
|--------------|--------------|
| `Survival_1` (Hagga Basin) | 12 GiB |
| `Overmap`                  | 2 GiB  |

Plus ~2-3 GiB for k3s, Postgres, RabbitMQ, gateway, director and text-router.
Budget **16 GiB** for a basic world; 32 GiB+ if you enable Deep Desert and the
story/social maps.

## How it works

```
Docker container (--privileged)
└─ k3s  (single node, v1.34.5+k3s1 — the version Funcom ships)
   ├─ cert-manager
   ├─ funcom-operators        battlegroup / database / server / utilities operators
   └─ funcom-seabass-<world>  the world, created from a BattleGroup CR:
        Postgres · RabbitMQ ×2 · server-gateway · bg-director ·
        text-router · filebrowser · seabass-server game pods (per map)
```

`build.sh` produces the image. `image/entrypoint.sh` starts k3s, runs
`install.sh` (operators + cert-manager) then `create-world.sh` (renders
Funcom's world template from your env vars and applies the BattleGroup CR).

See `CLAUDE.md`, `DISTRIBUTION_PLAN.md` and `POC_PLAN.md` for the full design
and the research trail behind it.

## Caveats

- `--privileged` is required. k3s needs to mount cgroups and manage iptables.
  This is the same requirement every k3s-in-Docker image has.
- amd64 only — Funcom's server images are amd64.
- One world per container.
- This is an unofficial community project. It runs Funcom's unmodified
  binaries; it does not bypass Funcom Live Services authentication — you still
  need a valid self-hosting token.
