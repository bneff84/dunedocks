#!/usr/bin/env bash
# create-world.sh — render Funcom's world-template + apply BattleGroup CR.
#
# Idempotent: on first boot generates secrets and a stable WORLD_UNIQUE_NAME
# from FLS_TOKEN's HostId claim; on later boots reuses persisted state from
# /data/world/.world.env so the same world keeps the same UUID + passwords.
#
# Env contract:
#   FLS_TOKEN         (required) JWT from the Dune account page.
#   WORLD_NAME        (required on first boot) display name, <= 50 chars.
#   WORLD_REGION      (required on first boot) one of:
#                     Asia | Europe | "North America" | Oceania | "South America"
#   EXTERNAL_IP       (optional) host's public IP for HOST_DATACENTER_IP_ADDRESS.
#                     Defaults to 127.0.0.1 (LAN only).
#   START_BATTLEGROUP (optional, default true) — patch spec.stop=false at end.
#   SERVER_PASSWORD     (optional) join password for the whole battlegroup.
#   SERVER_DISPLAY_NAME (optional) in-game display name for every Sietch.
set -euo pipefail

log() { printf '[create-world %(%H:%M:%S)T] %s\n' -1 "$*" >&2; }

DUNEDOCKS_HOME="${DUNEDOCKS_HOME:-/opt/dunedocks}"
STEAM_DIR="${STEAM_DIR:-/data/steam}"
STATE_FILE="/data/world/.world.env"
TEMPLATE_DIR="${STEAM_DIR}/scripts/setup/templates"
CONFIG_DIR="${STEAM_DIR}/scripts/setup/config"
USERSETTINGS_MARKER="/data/world/.usersettings-applied"

require_env() {
    if [[ -z "${!1:-}" ]]; then
        log "ERROR: env var $1 is required"
        return 1
    fi
}

# Random string helpers. We deliberately avoid the `producer | head -c N`
# idiom: head closes the pipe early, the producer gets SIGPIPE, and under
# `set -o pipefail` that aborts the whole script. Instead we capture a fixed
# block of randomness and substring it in bash.
rand_lower() {  # $1 lowercase letters
    local raw
    raw=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-z')
    printf '%s' "${raw:0:$1}"
}
rand_alnum() {  # $1 alphanumeric characters
    local raw
    raw=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
    printf '%s' "${raw:0:$1}"
}

# Decode HostId from FLS JWT: base64-decode the payload (segment 2), pull
# .HostId, lowercase. Mirrors upstream world.sh:get_fls_token_information.
decode_host_id() {
    local jwt="$1" payload pad
    payload=$(printf '%s' "$jwt" | cut -d. -f2)
    pad=$(( (4 - ${#payload} % 4) % 4 ))
    if (( pad > 0 )); then
        payload="${payload}$(printf '=%.0s' $(seq 1 "$pad"))"
    fi
    printf '%s' "$payload" | base64 -d 2>/dev/null \
        | jq -r '.HostId // empty' 2>/dev/null \
        | tr '[:upper:]' '[:lower:]'
}

load_or_generate_state() {
    mkdir -p /data/world
    if [[ -f "$STATE_FILE" ]]; then
        log "loading persistent state from $STATE_FILE"
        # shellcheck disable=SC1090
        source "$STATE_FILE"
        return 0
    fi

    log "no persistent state; generating fresh world"
    require_env FLS_TOKEN
    require_env WORLD_NAME
    require_env WORLD_REGION

    local host_id rand6
    host_id=$(decode_host_id "$FLS_TOKEN")
    if [[ -z "$host_id" ]]; then
        log "WARNING: could not decode HostId from FLS_TOKEN (not a valid JWT?)."
        log "         Using a synthetic placeholder so the operators can still reconcile."
        host_id="fakehost$(rand_lower 8)"
    fi
    rand6=$(rand_lower 6)

    {
        printf 'WORLD_UNIQUE_NAME=%s\n' "sh-${host_id}-${rand6}"
        printf 'WORLD_NAME=%q\n' "$WORLD_NAME"
        printf 'WORLD_REGION=%q\n' "$WORLD_REGION"
        printf 'POSTGRES_PASS=%s\n' "$(rand_alnum 24)"
        printf 'DUNE_PASS=%s\n' "$(rand_alnum 24)"
        printf 'RMQ_SECRET=%s\n' "$(openssl rand 64 | base64 -w 0)"
    } > "$STATE_FILE"
    chmod 0600 "$STATE_FILE"
    # shellcheck disable=SC1090
    source "$STATE_FILE"
    log "generated WORLD_UNIQUE_NAME=${WORLD_UNIQUE_NAME}"
}

render_and_apply() {
    if [[ ! -d "$TEMPLATE_DIR" ]]; then
        log "ERROR: template dir not found at $TEMPLATE_DIR"
        log "       Bind-mount the Steam install or wait for steamcmd to populate /data/steam."
        return 1
    fi

    local ns="funcom-seabass-${WORLD_UNIQUE_NAME}"
    local work
    work=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf $work" RETURN

    local version_tag
    version_tag=$(cat "${STEAM_DIR}/images/battlegroup/version.txt" 2>/dev/null || echo "0-0-shipping")
    log "image tag from version.txt: ${version_tag}"

    local external_ip="${EXTERNAL_IP:-127.0.0.1}"
    log "HOST_DATACENTER_IP_ADDRESS will be set to ${external_ip}"

    cp "$TEMPLATE_DIR/world-template.yaml" "$work/world.yaml"
    cp "$TEMPLATE_DIR/fls-secret.yaml"     "$work/fls-secret.yaml"
    cp "$TEMPLATE_DIR/rmq-secret.yaml"     "$work/rmq-secret.yaml"

    # Mirrors upstream world.sh:prepare_templates substitutions.
    sed -i \
        -e "s/{WORLD_NAME}/${WORLD_NAME}/g" \
        -e "s/{WORLD_UNIQUE_NAME}/${WORLD_UNIQUE_NAME}/g" \
        -e "s/{WORLD_REGION}/${WORLD_REGION}/g" \
        -e "s/{WORLD_IMAGE_TAG}/${version_tag}/g" \
        -e "s/{WORLD_POSTGRES_PASS}/${POSTGRES_PASS}/g" \
        -e "s/{WORLD_DUNE_PASS}/${DUNE_PASS}/g" \
        "$work/world.yaml"
    # FLS token also appears inline in the world template (director + gateway).
    # The token contains '/' so use | delimiter.
    sed -i "s|{FLS_SECRET}|${FLS_TOKEN}|g" "$work/world.yaml"
    sed -i "s|{FLS_SECRET}|${FLS_TOKEN}|g" "$work/fls-secret.yaml"
    # RMQ secret is base64 which also contains '/', so | delimiter again.
    sed -i "s|{RMQ_SECRET}|${RMQ_SECRET}|g" "$work/rmq-secret.yaml"

    # Substitute the dev placeholder external IP. Funcom's template hardcodes
    # 127.0.0.1 in HOST_DATACENTER_IP_ADDRESS on bg-director + server-gateway.
    sed -i "s|value: 127.0.0.1|value: ${external_ip}|g" "$work/world.yaml"

    log "ensuring namespace ${ns}"
    kubectl create ns "$ns" --dry-run=client -o yaml | kubectl apply -f -

    log "applying fls + rmq secrets"
    kubectl apply -n "$ns" -f "$work/fls-secret.yaml"
    kubectl apply -n "$ns" -f "$work/rmq-secret.yaml"

    # BattleGroup CR is huge — annotation-stashed last-applied would exceed
    # the 256KiB metadata limit. Server-side apply doesn't use annotations.
    # Retry: the battlegroup-operator's admission webhook can momentarily be
    # unreachable right after the operators come up.
    log "applying BattleGroup CR (server-side)"
    local attempt
    for attempt in 1 2 3 4 5; do
        if kubectl apply --server-side --force-conflicts -n "$ns" -f "$work/world.yaml"; then
            log "BattleGroup applied to namespace ${ns}"
            return 0
        fi
        log "BattleGroup apply failed (attempt ${attempt}/5); webhook may not be ready, retrying in 15s"
        sleep 15
    done
    log "ERROR: BattleGroup CR apply failed after 5 attempts"
    return 1
}

# Rewrite an INI file so that <key> is set to <value> under [ConsoleVariables],
# removing any prior (commented or live) definition. Done in pure bash — the
# value can contain characters (/, &) that would break sed's replacement.
inject_console_var() {
    local file="$1" key="$2" value="$3"
    local tmp inserted=0 line
    tmp=$(mktemp)
    while IFS= read -r line || [[ -n "$line" ]]; do
        # drop existing definitions of this key (commented or not)
        if [[ "$line" =~ ^[[:space:]]*\;?[[:space:]]*${key//./\\.}[[:space:]]*= ]]; then
            continue
        fi
        printf '%s\n' "$line" >> "$tmp"
        if (( inserted == 0 )) && [[ "$line" =~ ^\[ConsoleVariables\][[:space:]]*$ ]]; then
            printf '%s="%s"\n' "$key" "$value" >> "$tmp"
            inserted=1
        fi
    done < "$file"
    if (( inserted == 0 )); then
        printf '\n[ConsoleVariables]\n%s="%s"\n' "$key" "$value" >> "$tmp"
    fi
    mv "$tmp" "$file"
}

# Funcom restricts these values: no ' or | , and the value is wrapped in " so
# a literal " is also out. Reject those rather than produce a broken INI.
valid_setting_value() {
    case "$1" in
        *\'*|*\|*|*\"*|*\\*) return 1 ;;
        *) return 0 ;;
    esac
}

# Apply Funcom's battlegroup-wide User*.ini (PVP, landclaims, sandworm, etc.)
# into the world's Saved/UserSettings, injecting the join password / display
# name from env vars. Mirrors upstream battlegroup.sh:apply_default_usersettings.
#
# Runs once per world (gated by USERSETTINGS_MARKER) so it never clobbers later
# hand-edits made through the filebrowser web UI. Delete the marker to re-apply.
apply_usersettings() {
    if [[ -f "$USERSETTINGS_MARKER" ]]; then
        log "user settings already applied; skipping (delete ${USERSETTINGS_MARKER} to re-apply)"
        return 0
    fi
    if [[ ! -d "$CONFIG_DIR" ]]; then
        log "no upstream config dir at ${CONFIG_DIR}; skipping user settings"
        return 0
    fi

    local ns="funcom-seabass-${WORLD_UNIQUE_NAME}"

    log "waiting for the filebrowser pod (carries the world's Saved/ volume) ..."
    local fb_pod="" deadline=$(( $(date +%s) + 240 ))
    while (( $(date +%s) < deadline )); do
        fb_pod=$(kubectl get pods -n "$ns" -l role=igw-filebrowser \
            --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null | head -n1)
        if [[ -n "$fb_pod" ]] && \
           [[ "$(kubectl get pod -n "$ns" "$fb_pod" -o jsonpath='{.status.phase}' 2>/dev/null)" == "Running" ]]; then
            break
        fi
        fb_pod=""
        sleep 5
    done
    if [[ -z "$fb_pod" ]]; then
        log "WARNING: filebrowser pod not ready in time; user settings not applied"
        return 0
    fi

    local work
    work=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf $work" RETURN
    cp "$CONFIG_DIR"/User*.ini "$work/" 2>/dev/null || true

    local engine_ini="$work/UserEngine.ini"
    if [[ -f "$engine_ini" ]]; then
        if [[ -n "${SERVER_PASSWORD:-}" ]]; then
            if valid_setting_value "$SERVER_PASSWORD"; then
                inject_console_var "$engine_ini" "Bgd.ServerLoginPassword" "$SERVER_PASSWORD"
                log "join password configured — the world is now password-protected"
            else
                log "WARNING: SERVER_PASSWORD contains a disallowed character ( ' | \" \\ ); leaving the server open"
            fi
        fi
        if [[ -n "${SERVER_DISPLAY_NAME:-}" ]]; then
            if valid_setting_value "$SERVER_DISPLAY_NAME"; then
                inject_console_var "$engine_ini" "Bgd.ServerDisplayName" "$SERVER_DISPLAY_NAME"
                log "in-game display name set to: ${SERVER_DISPLAY_NAME}"
            else
                log "WARNING: SERVER_DISPLAY_NAME contains a disallowed character; ignoring it"
            fi
        fi
    fi

    kubectl exec -n "$ns" "$fb_pod" -- mkdir -p /srv/UserSettings
    local f
    for f in "$work"/User*.ini; do
        [[ -f "$f" ]] || continue
        kubectl cp "$f" "${ns}/${fb_pod}:/srv/UserSettings/$(basename "$f")"
        log "applied $(basename "$f") to Saved/UserSettings"
    done
    touch "$USERSETTINGS_MARKER"
}

start_world() {
    if [[ "${START_BATTLEGROUP:-true}" != "true" ]]; then
        log "START_BATTLEGROUP=${START_BATTLEGROUP}; leaving spec.stop=true (no game-server pods)"
        return 0
    fi
    local ns="funcom-seabass-${WORLD_UNIQUE_NAME}"
    log "patching BattleGroup spec.stop=false to start game servers"
    kubectl patch -n "$ns" "battlegroup/${WORLD_UNIQUE_NAME}" \
        --type=merge -p '{"spec":{"stop":false}}'
}

main() {
    require_env FLS_TOKEN || return 1
    load_or_generate_state
    render_and_apply
    apply_usersettings
    start_world
    log "create-world.sh done. Watch: kubectl -n funcom-seabass-${WORLD_UNIQUE_NAME} get pods"
}

main "$@"
