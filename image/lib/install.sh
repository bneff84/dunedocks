#!/usr/bin/env bash
# install.sh — applied in order from entrypoint.sh after k3s is Ready.
#
# Brings the Funcom stack from "fresh k3s" to "operators reconciling".
# Idempotent — safe to re-run on every container boot.
set -euo pipefail

log() { printf '[install %(%H:%M:%S)T] %s\n' -1 "$*" >&2; }

DUNEDOCKS_HOME="${DUNEDOCKS_HOME:-/opt/dunedocks}"
MANIFESTS="${DUNEDOCKS_HOME}/manifests"
STEAM_DIR="${STEAM_DIR:-/data/steam}"

require_steam_dir() {
    if [[ ! -d "${STEAM_DIR}/images/operators" ]]; then
        log "ERROR: ${STEAM_DIR} does not look like a Funcom self-hosted server install (no images/operators)."
        log "       Bind-mount the Steam dir to ${STEAM_DIR} or run steamcmd first (M4 will do this)."
        return 1
    fi
}

import_tarballs() {
    local subdir="$1"
    local pattern="${2:-*.tar}"
    local d="${STEAM_DIR}/images/${subdir}"
    if [[ ! -d "$d" ]]; then
        log "skip: no ${d}"
        return 0
    fi
    log "importing tarballs from ${d}"
    for tar in "$d"/${pattern}; do
        [[ -f "$tar" ]] || continue
        log "  ctr import $(basename "$tar")"
        ctr -n k8s.io images import "$tar" >/dev/null
    done
}

apply_funcom_crds() {
    log "applying Funcom CRDs + rbac-update from ${STEAM_DIR}/images/operators/crds/"
    # battlegroups CRD is too big for client-side apply (annotation > 256k);
    # use --server-side which doesn't store last-applied in annotations.
    kubectl apply --server-side --force-conflicts -f "${STEAM_DIR}/images/operators/crds/"
}

apply_cert_manager() {
    log "applying cert-manager v1.8.0"
    kubectl apply -f "${MANIFESTS}/cert-manager/cert-manager-v1.8.0.yaml"
    log "waiting for cert-manager Deployments to be Available ..."
    for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
        kubectl -n cert-manager wait --for=condition=Available --timeout=300s "deployment/${d}"
    done
}

apply_funcom_manifests() {
    # Order matters: namespace first, then RBAC + SAs + Services, then
    # Issuer/Certs (need cert-manager up), then Deployments + Webhook configs.
    local order=(
        "${MANIFESTS}/funcom/00-namespace.yaml"
        "${MANIFESTS}/funcom/serviceaccount"
        "${MANIFESTS}/funcom/role"
        "${MANIFESTS}/funcom/rolebinding"
        "${MANIFESTS}/funcom/clusterrolebinding"
        "${MANIFESTS}/funcom/service"
        "${MANIFESTS}/funcom/01-cert-manager-bindings.yaml"
        "${MANIFESTS}/funcom/deployment"
        "${MANIFESTS}/funcom/mutatingwebhookconfiguration"
        "${MANIFESTS}/funcom/validatingwebhookconfiguration"
    )
    for path in "${order[@]}"; do
        if [[ -d "$path" ]]; then
            log "kubectl apply -f ${path}/"
            kubectl apply -f "$path"
        elif [[ -f "$path" ]]; then
            log "kubectl apply -f ${path}"
            kubectl apply -f "$path"
        fi
    done
}

# Reconcile operator image tags to whatever version the Steam download
# currently ships (images/operators/version.txt). Our baked manifests pin a
# known-good version; if Funcom ships a newer operator build, this rolls the
# deployments to it — mirrors upstream operator.sh:patch_operator_deployments.
# The matching image must already be in containerd (import_tarballs handles
# that earlier in main()).
reconcile_operator_version() {
    local vfile="${STEAM_DIR}/images/operators/version.txt"
    if [[ ! -f "$vfile" ]]; then
        log "no operator version.txt; skipping version reconcile"
        return 0
    fi
    local want
    want=$(tr -d '[:space:]' < "$vfile")
    [[ -n "$want" ]] || return 0
    for op in battlegroup database server utilities; do
        local dep="${op}operator-controller-manager"
        local want_image="registry.funcom.com/funcom/self-hosting/igw-k8s-${op}-operator:${want}"
        local cur
        cur=$(kubectl -n funcom-operators get "deployment/${dep}" \
            -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].image}' 2>/dev/null || true)
        if [[ -n "$cur" && "$cur" != "$want_image" ]]; then
            log "operator ${op}: ${cur} -> ${want_image}"
            kubectl -n funcom-operators set image "deployment/${dep}" "manager=${want_image}"
        fi
    done
}

scale_operators() {
    log "scaling operator deployments to 1"
    for op in battlegroup database server utilities; do
        kubectl -n funcom-operators scale "deployment/${op}operator-controller-manager" --replicas=1
    done
}

# Block until every operator Deployment is Available. The operators serve
# admission webhooks for the BattleGroup CRD — applying a BattleGroup before
# the webhooks are reachable fails. create-world.sh runs right after install.sh,
# so this wait is what makes the unattended boot path reliable.
wait_for_operators() {
    log "waiting for operator deployments to be Available ..."
    for op in battlegroup database server utilities; do
        if ! kubectl -n funcom-operators wait --for=condition=Available --timeout=300s \
            "deployment/${op}operator-controller-manager"; then
            log "WARNING: ${op} operator did not become Available within 300s"
        fi
    done
}

main() {
    require_steam_dir
    import_tarballs prerequisites
    import_tarballs operators
    import_tarballs battlegroup
    apply_funcom_crds
    apply_cert_manager
    apply_funcom_manifests
    reconcile_operator_version
    scale_operators
    wait_for_operators
    log "install.sh finished — operators are up. Check: kubectl -n funcom-operators get pods"
}

main "$@"
