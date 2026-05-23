#!/usr/bin/env python3
"""Convert extracted operator Deployment JSON to image-ready YAML.

Patches applied:
  - image ref: local/funcom/igw-k8s-<op>-operator:v1.3.0
            -> registry.funcom.com/funcom/self-hosting/igw-k8s-<op>-operator:<DEFAULT_OPERATOR_VERSION>
    (matches the version shipped in the Linux Steam depot's images/operators/version.txt)
  - strip spec.template.spec.nodeSelector (we're single-node)
  - strip spec.template.spec.tolerations (we're single-node)

This is a one-shot build-time helper. The entrypoint will further patch the
image tag at runtime if /data/steam/images/operators/version.txt disagrees.
"""
from __future__ import annotations
import json
import pathlib
import sys

try:
    import yaml  # type: ignore
except ImportError:
    print("PyYAML is required: pip install pyyaml", file=sys.stderr)
    sys.exit(1)

DEFAULT_OPERATOR_VERSION = "v1.5.0"  # matches images/operators/version.txt in the Linux depot
REGISTRY = "registry.funcom.com/funcom/self-hosting"

repo_root = pathlib.Path(__file__).resolve().parent.parent
src_dir = repo_root / "extracted"
out_dir = repo_root / "image" / "manifests" / "operators"
out_dir.mkdir(parents=True, exist_ok=True)

OPERATORS = ["battlegroup", "database", "server", "utilities"]


def patch(op: str, doc: dict) -> dict:
    spec = doc["spec"]["template"]["spec"]
    # Patch image refs on the manager container.
    for container in spec["containers"]:
        if container["name"] == "manager":
            container["image"] = f"{REGISTRY}/igw-k8s-{op}-operator:{DEFAULT_OPERATOR_VERSION}"
            # Funcom's containerd has these tagged locally; Always would force a pull.
            container["imagePullPolicy"] = "IfNotPresent"
    # Strip nodeSelector + tolerations (single-node).
    spec.pop("nodeSelector", None)
    spec.pop("tolerations", None)
    return doc


def main() -> int:
    for op in OPERATORS:
        src = src_dir / f"{op}-operator-deployment.json"
        if not src.exists():
            print(f"ERROR: missing {src}", file=sys.stderr)
            return 1
        doc = json.loads(src.read_text())
        doc = patch(op, doc)
        out = out_dir / f"{op}-operator.yaml"
        out.write_text(
            "# Generated from extracted/" + src.name + " by scripts/convert-operator-manifests.py.\n"
            "# Hand edits will be overwritten — patch the script instead.\n"
            + yaml.safe_dump(doc, sort_keys=False)
        )
        print(f"wrote {out.relative_to(repo_root)}")

    # Also drop a namespace manifest — operators all live in funcom-operators.
    ns_doc = {
        "apiVersion": "v1",
        "kind": "Namespace",
        "metadata": {"name": "funcom-operators"},
    }
    ns_out = out_dir / "00-namespace.yaml"
    ns_out.write_text(yaml.safe_dump(ns_doc, sort_keys=False))
    print(f"wrote {ns_out.relative_to(repo_root)}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
