#!/usr/bin/env python3
"""Dump all Funcom + cert-manager Kubernetes resources from a kine state.db
into YAML files, using the kubectl.kubernetes.io/last-applied-configuration
annotation embedded in each protobuf value.

We don't bother decoding the k8s protobuf format — every resource Funcom
applied via `kubectl apply` carries the original JSON as an annotation.
"""
from __future__ import annotations
import json
import pathlib
import re
import sqlite3
import sys

try:
    import yaml  # type: ignore
except ImportError:
    print("PyYAML required: pip install pyyaml", file=sys.stderr)
    sys.exit(1)

db_path = pathlib.Path(sys.argv[1])
out_root = pathlib.Path(sys.argv[2])
out_root.mkdir(parents=True, exist_ok=True)

# Resource keys we care about — Funcom's operators, RBAC, cert-manager bits.
INCLUDE_PATTERNS = [
    r"funcom-operators",
    r"funcom\.com",
    r"battlegroupoperator",
    r"databaseoperator",
    r"serveroperator",
    r"utilitiesoperator",
    r"cert-manager\.io",
    r"/cert-manager/",
]
# Skip transient/runtime resources we don't need to recreate.
EXCLUDE_PATTERNS = [
    r"/registry/replicasets/",
    r"/registry/endpointslices/",
    r"/registry/events/",
    r"/registry/leases/",
    r"/registry/masterleases/",
    r"/registry/pods/",
    r"/registry/cert-manager\.io/certificaterequests/",  # auto-generated from Certificates
    r"/registry/cert-manager\.io/orders/",
    r"/registry/cert-manager\.io/challenges/",
]

include_re = re.compile("|".join(INCLUDE_PATTERNS))
exclude_re = re.compile("|".join(EXCLUDE_PATTERNS))

# Find the JSON object that follows the last-applied-configuration marker.
# The value blob is k8s protobuf, so the JSON we want is embedded as bytes
# preceded by a length prefix; we just search for the opening { and walk to
# the matching close brace.
LAST_APPLIED_MARKER = b"kubectl.kubernetes.io/last-applied-configuration"


def extract_last_applied(blob: bytes) -> dict | None:
    idx = blob.find(LAST_APPLIED_MARKER)
    if idx < 0:
        return None
    # After the marker key, the value bytes follow. Skip ahead to the first '{'.
    start = blob.find(b"{", idx)
    if start < 0:
        return None
    depth = 0
    in_str = False
    esc = False
    for i in range(start, len(blob)):
        c = blob[i:i + 1]
        if esc:
            esc = False
            continue
        if c == b'\\':
            esc = True
            continue
        if c == b'"':
            in_str = not in_str
            continue
        if in_str:
            continue
        if c == b'{':
            depth += 1
        elif c == b'}':
            depth -= 1
            if depth == 0:
                try:
                    return json.loads(blob[start:i + 1])
                except json.JSONDecodeError:
                    return None
    return None


def safe_filename(key: str) -> str:
    # /registry/deployments/funcom-operators/battlegroupoperator-controller-manager
    # -> deployments_battlegroupoperator-controller-manager.yaml
    parts = key.strip("/").split("/")
    if parts[0] == "registry":
        parts = parts[1:]
    return "_".join(parts).replace(".", "-") + ".yaml"


def main() -> int:
    conn = sqlite3.connect(db_path)
    cur = conn.cursor()
    cur.execute(
        "SELECT name, value FROM kine "
        "WHERE deleted = 0 AND id IN (SELECT MAX(id) FROM kine GROUP BY name)"
    )
    matched = 0
    skipped = 0
    no_last_applied = 0
    for name, value in cur:
        if not isinstance(name, (bytes, str)):
            continue
        name_s = name if isinstance(name, str) else name.decode("utf-8", "replace")
        if exclude_re.search(name_s):
            continue
        if not include_re.search(name_s):
            continue
        matched += 1
        if value is None:
            continue
        if isinstance(value, str):
            value = value.encode("latin-1")
        doc = extract_last_applied(value)
        if doc is None:
            no_last_applied += 1
            continue
        # Sub-dir by kind for readability.
        kind = doc.get("kind", "Unknown").lower()
        ns = doc.get("metadata", {}).get("namespace", "")
        sub = out_root / kind
        sub.mkdir(parents=True, exist_ok=True)
        fn_base = (f"{ns}-" if ns else "") + doc.get("metadata", {}).get("name", "anon")
        fn = re.sub(r"[^a-zA-Z0-9._-]", "_", fn_base) + ".yaml"
        out = sub / fn
        out.write_text(yaml.safe_dump(doc, sort_keys=False))
        print(f"{kind}/{fn}  <- {name_s}")
    print(f"\nmatched={matched} no_last_applied={no_last_applied}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
