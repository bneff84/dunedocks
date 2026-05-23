#!/usr/bin/env bash
# dunedocks entrypoint.
#
# Boot order on every container start (all idempotent, safe to re-run):
#
#   1. prepare /data/k3s as the persistent k3s state dir
#   2. drop scheduler.yaml into /etc/rancher/k3s for the kube-scheduler
#   3. if UPDATE_ON_START (default true): steamcmd app_update 4754530 into /data/steam
#   4. start k3s server in background
#   5. wait for k3s API readiness
#   6. run install.sh (CRDs + cert-manager + operators) — idempotent
#   7. run create-world.sh if FLS_TOKEN is set — idempotent
#   8. trap SIGTERM, tail k3s log as PID 1's foreground
set -euo pipefail

log() { printf '[dunedocks %(%H:%M:%S)T] %s\n' -1 "$*" >&2; }

DUNEDOCKS_HOME="${DUNEDOCKS_HOME:-/opt/dunedocks}"
K3S_DATA_DIR="${K3S_DATA_DIR:-/var/lib/rancher/k3s}"
STEAM_DIR="${STEAM_DIR:-/data/steam}"
STEAM_APP_ID="${STEAM_APP_ID:-4754530}"
UPDATE_ON_START="${UPDATE_ON_START:-true}"
EXTERNAL_IP="${EXTERNAL_IP:-}"

K3S_PID=""

# Funcom lists AVX2 as a hard CPU requirement for the Dune: Awakening server.
# The Unreal game-server binary executes AVX2 instructions and will die with
# SIGILL (illegal instruction) on a CPU without it — which would surface as an
# opaque crash-looping game pod 10+ minutes into boot. Check up front and fail
# fast with a clear message instead.
#
# CPU flags are not namespaced, so lscpu/proc/cpuinfo inside the container
# report the real host CPU. Set SKIP_CPU_CHECK=true to override (e.g. if a
# hypervisor masks the flag); the game servers still won't run without real
# AVX2 silicon.
check_cpu_avx2() {
    if [[ "${SKIP_CPU_CHECK:-false}" == "true" ]]; then
        log "SKIP_CPU_CHECK=true — skipping the AVX2 CPU requirement check"
        return 0
    fi
    local flags=""
    if command -v lscpu >/dev/null 2>&1; then
        flags=$(lscpu 2>/dev/null | grep -iE '^flags' || true)
    fi
    # /proc/cpuinfo is the fallback — always present, no package needed.
    if [[ -z "$flags" ]]; then
        flags=$(grep -m1 -iE '^flags' /proc/cpuinfo 2>/dev/null || true)
    fi
    if [[ " ${flags,,} " == *" avx2 "* ]]; then
        log "CPU check: AVX2 supported"
        return 0
    fi
    log "================================================================"
    log "FATAL: this CPU does not report AVX2 support."
    log ""
    log "Funcom lists AVX2 as a hard requirement for the Dune: Awakening"
    log "self-hosted server. The Unreal game-server binary will crash with"
    log "SIGILL on a CPU without it. Aborting before doing any work."
    log ""
    log "If you are certain this is a false negative (e.g. a hypervisor"
    log "masking CPU flags), override with  -e SKIP_CPU_CHECK=true  — but"
    log "the game servers genuinely will not run without AVX2 silicon."
    log "================================================================"
    return 1
}

# k3s runs dozens of containers, and the Kubernetes controllers among them
# (cert-manager, the Funcom operators, metrics-server, local-path-provisioner)
# each create inotify watchers to follow certs/configs. inotify limits are a
# host-global kernel resource; many distros — Unraid especially — ship a
# default max_user_instances (often 128) far too low for a full cluster.
# Exhaustion surfaces as Go controllers crash-looping with "failed to create
# fsnotify watcher: too many open files". This privileged container can write
# host sysctls, so raise the limits here rather than requiring host-side setup.
raise_inotify_limits() {
    local spec key want have path
    for spec in "max_user_instances 8192" "max_user_watches 1048576"; do
        key=${spec% *}
        want=${spec#* }
        path="/proc/sys/fs/inotify/${key}"
        have=$(cat "$path" 2>/dev/null || echo 0)
        [[ "$have" =~ ^[0-9]+$ ]] || have=0
        if (( have >= want )); then
            log "inotify ${key}=${have} (already sufficient)"
        elif echo "$want" > "$path" 2>/dev/null; then
            log "inotify ${key}: raised ${have} -> ${want}"
        else
            log "WARNING: could not raise fs.inotify.${key} (have ${have}, want ${want})."
            log "         Kubernetes controllers may crash-loop with 'too many open"
            log "         files'. Fix on the host: sysctl -w fs.inotify.${key}=${want}"
        fi
    done
}

prepare_k3s_data_dir() {
    if [[ -L "${K3S_DATA_DIR}" ]]; then
        return 0
    fi
    if [[ -d "${K3S_DATA_DIR}" && -z "$(ls -A "${K3S_DATA_DIR}" 2>/dev/null)" ]]; then
        rmdir "${K3S_DATA_DIR}"
    fi
    if [[ ! -e "${K3S_DATA_DIR}" ]]; then
        ln -sfn /data/k3s "${K3S_DATA_DIR}"
    fi
}

install_scheduler_config() {
    mkdir -p /etc/rancher/k3s
    cp -f "${DUNEDOCKS_HOME}/manifests/scheduler.yaml" /etc/rancher/k3s/scheduler.yaml
}

steamcmd_update() {
    if [[ "${UPDATE_ON_START}" != "true" ]]; then
        log "UPDATE_ON_START=${UPDATE_ON_START}; skipping steamcmd"
        return 0
    fi
    if ! command -v steamcmd >/dev/null 2>&1; then
        log "WARNING: steamcmd not found; skipping update"
        return 0
    fi
    mkdir -p "$STEAM_DIR"

    # steamcmd intermittently fails app_update with "(Missing configuration)" —
    # a transient failure to fetch the app's depot config from Steam, NOT a
    # disk/auth/app-id problem. It almost always clears on a retry, so attempt
    # the update several times before giving up. Still best-effort overall: a
    # final failure logs a WARNING and lets the cluster boot with whatever is
    # already on disk. ich777's containers behave the same way.
    local attempts=5 attempt=1
    while (( attempt <= attempts )); do
        log "running steamcmd app_update ${STEAM_APP_ID} (force_install_dir=${STEAM_DIR}), attempt ${attempt}/${attempts} ..."
        if steamcmd \
            +set_spew_level 1 1 \
            +force_install_dir "$STEAM_DIR" \
            +login anonymous \
            +app_update "$STEAM_APP_ID" validate \
            +logoff +quit; then
            log "steamcmd update completed"
            return 0
        fi
        log "WARNING: steamcmd attempt ${attempt}/${attempts} failed."
        (( attempt++ )) || true
        if (( attempt <= attempts )); then
            sleep 15
        fi
    done
    log "WARNING: steamcmd failed after ${attempts} attempts — often a transient"
    log "         '(Missing configuration)' response from Steam. Continuing with"
    log "         existing /data/steam contents; restart the container to retry."
}

# Detect the container's primary internal IPv4 — the address k3s should use as
# the apiserver advertise-address and that cluster pods route to for the
# `kubernetes` Service. Prefer the source IP of the default route; fall back to
# hostname -i. Empty result means "could not determine".
detect_internal_ip() {
    local ip=""
    if command -v ip >/dev/null 2>&1; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
             | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
    fi
    if [[ -z "$ip" ]]; then
        ip=$(hostname -i 2>/dev/null | tr ' ' '\n' \
             | grep -E '^[0-9]+(\.[0-9]+){3}$' | grep -v '^127\.' | head -n1 || true)
    fi
    printf '%s' "$ip"
}

start_k3s() {
    log "starting k3s (data dir ${K3S_DATA_DIR})"
    # --node-name MUST be stable across container recreations. By default k3s
    # derives the node name from the hostname (the container ID), which changes
    # every `docker run`. A changed name vs. the persisted /data/k3s state
    # makes the kubelet fail CSINode init and panic. A fixed name keeps the
    # persisted node identity valid forever.
    local k3s_args=(
        server
        --node-name "${K3S_NODE_NAME:-dunedocks}"
        --kubelet-arg "eviction-hard=memory.available<100Mi,nodefs.available<1%,nodefs.inodesFree<1%,imagefs.available<1%,imagefs.inodesFree<1%"
        --kubelet-arg "image-gc-high-threshold=99"
        --kubelet-arg "image-gc-low-threshold=98"
        --disable traefik
        --kube-scheduler-arg "config=/etc/rancher/k3s/scheduler.yaml"
    )
    # The seabass-server game pods advertise their client-facing connect
    # address from the k3s node's ExternalIP (upstream run.sh), so we publish
    # EXTERNAL_IP via --node-external-ip. CAVEAT: k3s's apiserver
    # --advertise-address *defaults to the node ExternalIP*; left implicit it
    # makes the in-cluster `kubernetes` Service (10.43.0.1) advertise an IP the
    # apiserver does not listen on, and every controller crash-loops with
    # "connection refused". So --node-external-ip MUST be paired with an
    # explicit --advertise-address pinned to the container's internal IP. The
    # two are coupled here: if the internal IP can't be detected we set
    # neither, so a detection failure degrades the game-server address but
    # never breaks cluster networking.
    if [[ -n "${EXTERNAL_IP}" ]]; then
        local internal_ip
        internal_ip=$(detect_internal_ip)
        if [[ -n "$internal_ip" ]]; then
            log "k3s addressing: ExternalIP=${EXTERNAL_IP} (game clients), advertise-address=${internal_ip} (cluster)"
            k3s_args+=(--node-external-ip "${EXTERNAL_IP}" --advertise-address "${internal_ip}")
        else
            log "WARNING: could not detect the container's internal IP; skipping"
            log "         --node-external-ip so the apiserver stays reachable."
            log "         Game clients will get an unroutable address until fixed."
        fi
    fi
    nohup /usr/local/bin/k3s "${k3s_args[@]}" > /var/log/k3s.log 2>&1 &
    K3S_PID=$!
    log "k3s pid=${K3S_PID}"
}

wait_for_k3s_ready() {
    log "waiting for k3s API ..."
    local deadline=$(( $(date +%s) + 180 ))
    local api_ready=0
    while (( $(date +%s) < deadline )); do
        if kubectl get --raw=/readyz >/dev/null 2>&1; then
            api_ready=1
            log "k3s API ready ($(kubectl get nodes --no-headers | awk '{print $1, $2}'))"
            break
        fi
        sleep 2
    done
    if (( api_ready == 0 )); then
        log "ERROR: k3s API did not become ready within 180s"
        tail -n 80 /var/log/k3s.log >&2 || true
        return 1
    fi
    # The API server answers /readyz within seconds of k3s starting — but k3s's
    # bundled containerd can still be coming up. On a warm restart (persisted
    # /data/k3s) the API is ready in ~4s, reliably losing the race: install.sh
    # then runs `ctr import` and gets connection-refused on the containerd
    # socket. Wait for containerd to actually answer before returning.
    log "waiting for containerd ..."
    local cd_deadline=$(( $(date +%s) + 120 ))
    while (( $(date +%s) < cd_deadline )); do
        if ctr namespace list >/dev/null 2>&1; then
            log "containerd ready"
            return 0
        fi
        sleep 2
    done
    log "ERROR: containerd did not become ready within 120s"
    tail -n 80 /var/log/k3s.log >&2 || true
    return 1
}

run_install() {
    if [[ ! -d "${STEAM_DIR}/images/operators" ]]; then
        log "skip install.sh: ${STEAM_DIR} not yet populated"
        return 0
    fi
    log "running install.sh"
    if "${DUNEDOCKS_HOME}/lib/install.sh"; then
        log "install.sh complete"
    else
        log "WARNING: install.sh failed; cluster is partially configured"
    fi
}

run_create_world() {
    if [[ -z "${FLS_TOKEN:-}" ]]; then
        log "FLS_TOKEN not set; skipping world creation. Set FLS_TOKEN + WORLD_NAME + WORLD_REGION and restart to create a world."
        return 0
    fi
    log "running create-world.sh"
    if "${DUNEDOCKS_HOME}/lib/create-world.sh"; then
        log "create-world.sh complete"
    else
        log "WARNING: create-world.sh failed"
    fi
}

# SIGTERM handler: gracefully shut down k3s so containerd/etcd flush state.
# Docker sends SIGTERM on `docker stop`, waits 10s, then SIGKILL.
shutdown() {
    log "received SIGTERM; shutting down k3s"
    if [[ -n "${K3S_PID}" ]] && kill -0 "${K3S_PID}" 2>/dev/null; then
        kill -TERM "${K3S_PID}" 2>/dev/null || true
        local deadline=$(( $(date +%s) + 30 ))
        while (( $(date +%s) < deadline )) && kill -0 "${K3S_PID}" 2>/dev/null; do
            sleep 1
        done
        if kill -0 "${K3S_PID}" 2>/dev/null; then
            log "k3s did not exit cleanly within 30s; sending SIGKILL"
            kill -KILL "${K3S_PID}" 2>/dev/null || true
        fi
    fi
    log "shutdown complete"
    exit 0
}

main() {
    log "dunedocks entrypoint starting; args: $*"
    check_cpu_avx2 || exit 1
    raise_inotify_limits
    prepare_k3s_data_dir
    install_scheduler_config
    steamcmd_update
    start_k3s

    # Interactive dev override.
    if (( $# > 0 )); then
        log "user override command: $*"
        trap shutdown SIGTERM SIGINT
        exec "$@"
    fi

    trap shutdown SIGTERM SIGINT
    wait_for_k3s_ready || exit 1
    run_install
    run_create_world

    log "dunedocks is up. Useful next commands:"
    log "  docker exec <name> kubectl get pods -A"
    log "  docker exec <name> kubectl -n funcom-seabass-<world> get pods"
    log "  docker logs -f <name>"
    # tail k3s log as foreground so docker logs is useful and SIGTERM reaches us
    tail -n+1 -F /var/log/k3s.log &
    local tail_pid=$!
    wait "${tail_pid}"
}

main "$@"
