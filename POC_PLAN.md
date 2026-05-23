# dunedocks — Phased POC / Test Plan

The goal is to determine, with progressively higher confidence, whether the Dune: Awakening Self-Hosted Server can run on Linux with no Wine and no Windows VM. Each phase has a **success criterion**, an **exit signal** (when to stop and report), and a **fallback** if blocked.

## Status legend

- ⬜ not started
- 🟡 in progress
- ✅ done (with key finding)
- ❌ blocked / dead end

## OUTCOME (2026-05-19)

**Feasibility proven end to end.** A single `docker run` of the dunedocks image
brings up k3s, cert-manager, all four Funcom operators, and a full BattleGroup
world — Postgres, RabbitMQ ×2, server-gateway, bg-director, text-router,
filebrowser, and the `seabass-server` Unreal game-server pods. The game servers
reach `EServerPhases::Running` (spawning NPCs, sandworms, spice fields) with no
GPU and no Xvfb. BattleGroup status: `Healthy`.

The only thing not exercised in-house is a real client login, because that
needs a genuine Funcom self-hosting token and the game client. With a fake
token the stack still runs; only the FLS auth calls to `sb-retail.fls.funcom.com`
are rejected (expected). See `DISTRIBUTION_PLAN.md` for the shipped build.

---

## Phase 0 — Inventory & static analysis ✅

**Purpose:** Confirm what's in the Steam download. No execution.

- ✅ `scripts/setup/k3s.sh` confirms upstream uses k3s + containerd via `ctr`.
- ✅ `images/*/version.txt` gives operator (`v1.5.0`) and battlegroup (`1963158-0-shipping`) versions.
- ✅ All 17 `.tar` files inspected: every one is `architecture: amd64`, `os: linux`.
- ✅ Game server image is Ubuntu 24.04 base, entrypoint `/home/dune/run.sh`.
- ✅ CRDs are `igw.funcom.com/v1`; 4 operators in `funcom-operators` namespace.
- ✅ Public ingress is a single Kubernetes NodePort `31982` (AMQP/TLS).

**Conclusion:** Linux-native. Wine path is conclusively unnecessary.

---

## Phase 1 — Image-level POC ✅

**Purpose:** Prove the upstream images run under standalone Docker (no k8s) at least to "process starts and complains about missing config".

- ✅ Already confirmed via image manifest inspection.
- 🟡 Optional micro-POC: `docker load < server-bg-director.tar && docker run --rm registry.funcom.com/funcom/self-hosting/seabass-server-bg-director:1963158-0-shipping --help` (and same for text-router, gateway). Expect "missing config" / "can't connect to RMQ" — *not* "exec format error", not segfault on missing libc, not "ELF interpreter not found".

**Success criterion:** Each non-server image starts a process and exits cleanly with a config error.
**Exit signal:** Any image fails to load with "exec format error" or unsupported architecture → STOP and reconsider.
**Fallback:** None. If the images themselves are broken, the project is dead.

---

## Phase 2 — k3s-in-Docker bring-up ⬜

**Hard constraint:** no bare-metal k3s on the host. Ever. The container is the unit of validation from this point on.

**Purpose:** Stand up k3s inside a `docker run --privileged` container, verify the prerequisite images all run.

- ⬜ Build a minimal scratch image: `FROM rancher/k3s:v1.34.5-k3s1` (the pinned version from the VHDX) + `apk add steamcmd jq` + bash + our extracted manifests.
- ⬜ Apply upstream `kubelet-config.yaml` equivalent (`failSwapOn=false`, `evictionHard`, etc.) plus the k3s server args we extracted (`--disable traefik`, `--kube-scheduler-arg=config=/etc/rancher/k3s/scheduler.yaml`).
- ⬜ Bind-mount the existing Steam Linux download into the container, run `ctr -n k8s.io images import` for each prerequisite tarball.
- ⬜ Verify coredns, cert-manager, local-path-provisioner, metrics-server come up `Ready` (`kubectl exec -- kubectl get pods -A`).

**Success criterion:** Inside-the-container `kubectl get pods -A` shows all prerequisites `Running`. `kubectl get nodes` shows `Ready`.
**Exit signal:** Container won't start (missing capability), k3s can't initialize containerd, or a prerequisite image fails for a host-cgroup reason. If we hit one: try widening capabilities, then try Docker's host-pid/host-net escape hatches, then escalate before considering anything bare-metal.

**Rejected alternatives:**
- `k3d` — adds a layer (k3d CLI on host, then k3s-in-docker) without buying us anything; the final artifact is supposed to *be* the k3s-in-docker image, so we may as well develop on the artifact itself.
- bare-host k3s — violates the no-bare-metal constraint and produces a host that needs cleaning up after each run.

---

## Phase 3 — Operators + CRDs ⬜

**Purpose:** Install the four Funcom operators and confirm they reconcile against a no-op BattleGroup spec.

- ⬜ Load all four operator tarballs via `ctr images import`.
- ⬜ Discover how upstream actually installs operators on first run. (Observation: `operator.sh` calls `kubectl set image deployment/...-controller-manager manager=...:<version>` but there's no `create deployment` call in the visible scripts — operators must already exist as deployments somewhere. Investigation needed: are they baked into a Helm chart we missed, into k3s auto-deploy manifests under `/var/lib/rancher/k3s/server/manifests/`, or into one of the operator tarballs themselves?)
- ⬜ Apply CRDs from `images/operators/crds/`.
- ⬜ Scale operator deployments to 1 (`scale_deployment`).
- ⬜ Verify `kubectl wait --for=condition=Available deploy --all -n funcom-operators` succeeds.

**Success criterion:** All four operator pods Ready, no CrashLoopBackOff, CRDs registered.
**Exit signal:** An operator can't talk to the kube-apiserver, or a CRD fails validation.
**Open question resolved (twice over):**

1. The operator Deployment manifests are NOT in the Linux Steam distribution. They live inside Funcom's pre-built Alpine VHDX, which ships in the **Windows depot (`4754531`)** we hadn't downloaded. We pulled it via `steamcmd +@sSteamCmdForcePlatformType windows` and extracted all four operator Deployment manifests from the VHDX via raw-grep + balanced-brace JSON walk — see `dunedocks/extracted/*-operator-deployment.json`.
2. `memory-focused-scheduler` is not a Deployment at all — it's a k3s `--kube-scheduler-arg=config=/etc/rancher/k3s/scheduler.yaml` profile. The config is 11 lines, saved to `dunedocks/extracted/scheduler.yaml`.

**Phase 3 is unblocked.** See `DISTRIBUTION_PLAN.md` "Blockers resolved by VHDX harvest" for full intel (k3s version pin, server args, deployment shape notes).

---

## Phase 4 — World creation (BattleGroup CR) ⬜

**Purpose:** Create one BattleGroup and watch the operators stand up the per-world resources (postgres, rmq, gateway, director, text-router) — **with the game-server replicas still at zero**.

- ⬜ Generate `FLS_SECRET` (user must supply real JWT from account page for a real game; for POC, an obviously-invalid token is fine to see how far we get).
- ⬜ Generate RMQ secret, postgres passwords.
- ⬜ Render `world-template.yaml` with our values + a host-supplied external IP.
- ⬜ `kubectl apply` namespace + secrets + BattleGroup CR.
- ⬜ Watch operator reconciliation: `kubectl get -n funcom-seabass-<world> all -w`.

**Success criterion:** Postgres `Ready`, both RabbitMQ statefulsets `Ready` and accepting AMQP, gateway pod doesn't CrashLoop on auth (it *will* fail FLS auth with a fake token — that's OK, what we want is the *pod itself* healthy enough to reach the auth-failure log line).
**Exit signal:** An operator throws a panic referencing a Windows-specific path or scheduler.
**Notes:**
- `schedulerName: memory-focused-scheduler` is referenced in the world template. We don't have evidence this scheduler is installed by upstream. May need to either install it or remove the field via patch. Likely the pods will sit `Pending` until we figure this out.

---

## Phase 5 — First game server pod ⬜

**Purpose:** Bring `Survival_1` to `replicas: 1` and confirm the seabass-server image runs.

- ⬜ Patch BattleGroup: `spec.stop: false`, or `kubectl patch battlegroup ... '{"spec":{"stop":false}}'`.
- ⬜ Watch `kubectl get serverstats -n funcom-seabass-<world>` until `Survival_1` enters a recognizable phase.
- ⬜ Check resource consumption: 12 GiB memory limit on Survival_1.
- ⬜ Tail logs for FLS auth, RMQ connect, asset load.

**Success criterion:** The Unreal server reaches its main loop (log line indicating "Game ready" or equivalent). FLS auth may still fail with a fake token; that's expected.
**Exit signal:** Server segfaults, hits missing-syscall, or fails to start Unreal due to GPU / Vulkan / EAC requirements.
**Notes:** Dedicated servers for Unreal games sometimes still want a GPU surface. If yes, we may need an Xvfb / EGL stub. This will surface in logs.

---

## Phase 6 — End-to-end client connection ⬜

**Purpose:** With a *real* FLS token, can a game client connect through our NodePort 31982?

- ⬜ Obtain a real self-hosting token from the Dune account page.
- ⬜ Re-apply BattleGroup with real token.
- ⬜ Port-forward / expose 31982 to the LAN (and optionally WAN if testing outside the local network).
- ⬜ Boot client; attempt to join self-hosted world.

**Success criterion:** Client reaches character creation / world join.
**Exit signal:** Funcom FLS rejects the self-hosting key because of "unsupported environment" or similar (would be a real surprise — the token is host-agnostic).

---

## Phase 7 — Idempotent re-run + upgrade flow ⬜

**Purpose:** Validate the "fully reconstructable from a fresh Steam download" requirement.

- ⬜ Delete the entire cluster. Re-run the install. Verify same outcome.
- ⬜ Simulate a Funcom update: pretend `images/battlegroup/version.txt` changed (rename tarballs to a fake new tag, edit version.txt). Run our upgrade flow. Verify operators get patched to new tag and BattleGroups get rolled.
- ⬜ Verify Postgres PVC survives an upgrade (game saves persist).

**Success criterion:** Two clean runs from scratch produce identical resource graphs. Upgrade flow does not lose data.

---

## Per-phase report-back protocol

After each phase:
1. Update this file's checkboxes.
2. If blocked: stop, document the blocker, and surface to user.
3. If a phase reveals a non-trivial architectural choice (e.g. "must use bare k3s not k3d"), record it in CLAUDE.md, not just here.

## Sub-agent delegation guidance

Phases that benefit from delegation to a sub-agent (to keep main context lean):
- **Phase 1 micro-POC** — Run docker load + run, report success/exit codes only. Delegate to a general-purpose agent.
- **Phase 3 "where do operator deployments come from"** investigation — Delegate to Explore agent with a tight query.
- **Phase 5 first-server log triage** — Long logs. Delegate to general-purpose agent to summarize.

Phases that must stay in main context (decisions, architectural choices):
- Phase 2 cluster-topology decision.
- Phase 4 design of our wrapper script's idempotency model.
- Phase 6 because it involves a real FLS token.
