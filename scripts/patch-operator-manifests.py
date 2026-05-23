#!/usr/bin/env python3
"""Patch Funcom operator Deployment manifests for our build:

- image refs:  local/funcom/igw-k8s-<op>-operator:v1.3.0
            -> registry.funcom.com/funcom/self-hosting/igw-k8s-<op>-operator:v1.5.0
  (matches what Funcom's setup/operator.sh kubectl-set-images to. The v1.5.0
  images come from /data/steam/images/operators/*.tar.)
- imagePullPolicy: Always -> IfNotPresent
  (we sideload via ctr; never pull from registry.funcom.com.)
- strip nodeSelector + tolerations: we're single-node, those labels/taints
  do not get applied anywhere in our build.
"""
from __future__ import annotations
import pathlib
import re
import sys

try:
    import yaml  # type: ignore
except ImportError:
    print("PyYAML required", file=sys.stderr)
    sys.exit(1)

REGISTRY = "registry.funcom.com/funcom/self-hosting"
TARGET_VERSION = "v1.5.0"
OPERATOR_NAMES = ["battlegroup", "database", "server", "utilities"]

# The kube-rbac-proxy sidecar in Funcom's manifests references
# gcr.io/kubebuilder/kube-rbac-proxy:v0.8.0, but gcr.io retired that
# image. quay.io/brancz/kube-rbac-proxy is the upstream-maintained
# location and ships the same tags.
KUBE_RBAC_PROXY_OLD = "gcr.io/kubebuilder/kube-rbac-proxy:v0.8.0"
KUBE_RBAC_PROXY_NEW = "quay.io/brancz/kube-rbac-proxy:v0.18.0"

dep_dir = pathlib.Path("image/manifests/funcom/deployment")


def patch_doc(doc: dict, path: pathlib.Path) -> bool:
    spec = doc.get("spec", {}).get("template", {}).get("spec", {})
    if not spec:
        return False
    changed = False
    for container in spec.get("containers", []):
        # Patch manager image to upstream v1.5.0 ref (matches Linux depot tarballs)
        if container.get("name") == "manager":
            image = container.get("image", "")
            m = re.match(r"local/funcom/igw-k8s-([a-z]+)-operator:.*", image)
            if m:
                op = m.group(1)
                new_image = f"{REGISTRY}/igw-k8s-{op}-operator:{TARGET_VERSION}"
                if container.get("image") != new_image:
                    container["image"] = new_image
                    changed = True
            if container.get("imagePullPolicy") != "IfNotPresent":
                container["imagePullPolicy"] = "IfNotPresent"
                changed = True
        # Patch retired gcr.io/kubebuilder/kube-rbac-proxy image.
        if container.get("image") == KUBE_RBAC_PROXY_OLD:
            container["image"] = KUBE_RBAC_PROXY_NEW
            changed = True
    if spec.pop("nodeSelector", None) is not None:
        changed = True
    if spec.pop("tolerations", None) is not None:
        changed = True
    return changed


def main() -> int:
    if not dep_dir.exists():
        print(f"no such dir: {dep_dir}", file=sys.stderr)
        return 1
    patched = 0
    for yml in sorted(dep_dir.glob("funcom-operators-*operator-controller-manager.yaml")):
        doc = yaml.safe_load(yml.read_text())
        if not patch_doc(doc, yml):
            print(f"  {yml.name}: no changes")
            continue
        yml.write_text(yaml.safe_dump(doc, sort_keys=False))
        patched += 1
        print(f"  {yml.name}: patched")
    print(f"patched {patched} deployments", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
