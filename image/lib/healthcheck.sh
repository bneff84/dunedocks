#!/usr/bin/env bash
# Docker HEALTHCHECK probe.
#
# Healthy = the in-container k3s API server answers /readyz. We deliberately
# do NOT gate health on the BattleGroup being "Healthy": a world legitimately
# spends minutes in transitional phases (schema init, image roll, restart)
# and a steam content update can briefly stop it. Flapping the container's
# health during normal operation would do more harm than good.
set -uo pipefail
exec 2>/dev/null
kubectl get --raw=/readyz >/dev/null 2>&1 || exit 1
exit 0
