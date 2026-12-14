#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# termprims is a Profile B leaf: zero runtime dependencies in every operating
# tree, no dependency on any sibling prim, and no dependency on any fulmen
# package.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "${root}"
fail=0

policy='
import os, re
OWN = {
    "termprims": "crates/termprims",
}
def canon(path):
    return os.path.normcase(os.path.realpath(path))
ROOT = canon(os.getcwd())
def forbidden(name):
    n = name.casefold()
    if "fulmen" in n:
        return True
    if n in OWN:
        return False
    return re.search(r"prims(?:$|[-_])", n) is not None
def own_dir(name):
    d = OWN.get(name.casefold())
    return None if d is None else os.path.normcase(os.path.normpath(os.path.join(ROOT, *d.split("/"))))
'

# Rust manifests: zero runtime dependencies and no sibling prim / fulmen deps.
manifests=(Cargo.toml crates/*/Cargo.toml)
if ! python3 -I -c "${policy}"'
import sys, tomllib
RUNTIME_KEYS = ("dependencies",)
ALL_KEYS = ("dependencies", "dev-dependencies", "dev_dependencies", "build-dependencies", "build_dependencies")
bad = []
def tables(doc, keys):
    for key in keys:
        yield key, doc.get(key, {})
    for target, spec in doc.get("target", {}).items():
        for key in keys:
            yield f"target.{target}.{key}", spec.get(key, {})
for path in sys.argv[1:]:
    doc = tomllib.load(open(path, "rb"))
    if path != "Cargo.toml":
        for table, deps in tables(doc, RUNTIME_KEYS):
            for alias, spec in deps.items():
                name = spec.get("package", alias) if isinstance(spec, dict) else alias
                if own_dir(name) is None:
                    bad.append(f"{path}: [{table}] {alias} (runtime dependencies are forbidden in termprims)")
    sources = list(tables(doc, ALL_KEYS)) + [(f"workspace.{k}", v) for k, v in tables(doc.get("workspace", {}), ALL_KEYS)]
    for table, deps in sources:
        for alias, spec in deps.items():
            name = spec.get("package", alias) if isinstance(spec, dict) else alias
            if forbidden(name):
                bad.append(f"{path}: [{table}] {alias}")
                continue
            home = own_dir(name)
            if home is None:
                continue
            ok = isinstance(spec, dict) and (
                spec.get("workspace") is True
                or ("path" in spec and "git" not in spec and "registry" not in spec
                    and canon(os.path.join(os.path.dirname(path), spec["path"])) == home)
            )
            if not ok:
                bad.append(f"{path}: [{table}] {alias} (own package outside its directory)")
for line in bad:
    print(line)
sys.exit(1 if bad else 0)
' ${manifests[@]+"${manifests[@]}"}; then
  echo "deps-check: Rust manifest violates leaf or zero-runtime-dependency policy" >&2
  fail=1
fi

if ! metadata="$(cargo metadata --locked --all-features --format-version 1 --manifest-path Cargo.toml 2>/dev/null)"; then
  echo "deps-check: cargo metadata --locked failed" >&2
  fail=1
elif ! printf '%s' "$metadata" | python3 -I -c "${policy}"'
import json, sys
bad = []
for p in json.load(sys.stdin)["packages"]:
    name = p["name"]
    if forbidden(name):
        bad.append(name)
    for d in p.get("dependencies", []):
        dep = d.get("name", "")
        if forbidden(dep):
            bad.append(f"{name} declares {dep}")
print("\n".join(sorted(bad)))
sys.exit(1 if bad else 0)'; then
  echo "deps-check: forbidden package in Rust resolved graph" >&2
  fail=1
fi

# TypeScript package: zero runtime dependencies, no forbidden devDependencies.
if ! python3 -I -c "${policy}"'
import json, os, sys
bad = []
pkg = json.load(open("bindings/typescript/package.json"))
for key in ("dependencies", "optionalDependencies", "peerDependencies", "bundleDependencies", "bundledDependencies"):
    if pkg.get(key):
        bad.append(f"bindings/typescript/package.json: {key} must be empty")
for name in pkg.get("devDependencies", {}):
    if forbidden(name):
        bad.append(f"bindings/typescript/package.json: devDependencies {name}")
lock_path = "bindings/typescript/package-lock.json"
if os.path.exists(lock_path):
    lock = json.load(open(lock_path))
    for where, entry in lock.get("packages", {}).items():
        if not where:
            continue
        name = entry.get("name") or where.rsplit("node_modules/", 1)[-1]
        if forbidden(name):
            bad.append(f"{lock_path}: {where}")
for line in bad:
    print(line)
sys.exit(1 if bad else 0)
'; then
  echo "deps-check: TypeScript package violates zero-dependency or leaf policy" >&2
  fail=1
fi

exit "${fail}"
