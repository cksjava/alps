#!/usr/bin/env python3
"""ALPS install-order resolver (stdlib only).

Reads port meta.yaml files and produces a topological install plan where every
dependency appears before its dependents. Cyclic edges are broken using:

  - depends.ignore_for_order
  - cycle_policy.install_before  (prefer installing this pkg before listed ones)
  - book_order                   (BLFS TOC position; lower installs first)
  - dropping recommended edges that participate in cycles

Used by: ``alps install`` / ``alps plan`` via bash wrapper.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from pathlib import Path


def _strip_q(s: str) -> str:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "'\"":
        return s[1:-1]
    return s


def parse_meta(path: Path) -> dict:
    """Minimal YAML subset reader for ALPS meta.yaml fields we need."""
    text = path.read_text(encoding="utf-8", errors="replace")
    meta: dict = {
        "name": path.parent.name,
        "book_order": 10**9,
        "depends": {
            "required": [],
            "recommended": [],
            "ignore_for_order": [],
        },
        "members": [],
        "cycle_policy": {"install_before": []},
        "page_kind": "",
    }
    lines = text.splitlines()
    i = 0
    section: str | None = None
    sub: str | None = None

    def read_dash_list(start: int) -> tuple[list[str], int]:
        """Read consecutive '  - item' lines (BLFS meta style, indent flexible)."""
        items: list[str] = []
        j = start
        while j < len(lines):
            raw = lines[j]
            if not raw.strip() or raw.lstrip().startswith("#"):
                j += 1
                continue
            m = re.match(r"^(\s*)-\s+(.*)$", raw)
            if not m:
                break
            items.append(_strip_q(m.group(2).split(" #")[0]))
            j += 1
        return items, j

    while i < len(lines):
        line = lines[i]
        if not line.strip() or line.lstrip().startswith("#"):
            i += 1
            continue

        m = re.match(r"^([A-Za-z0-9_]+):\s*(.*)$", line)
        if m and not line.startswith(" "):
            key, rest = m.group(1), m.group(2).strip()
            section, sub = key, None
            if key == "name" and rest:
                meta["name"] = _strip_q(rest)
            elif key == "book_order" and rest:
                try:
                    meta["book_order"] = int(rest)
                except ValueError:
                    pass
            elif key == "page_kind" and rest:
                meta["page_kind"] = _strip_q(rest)
            elif key == "members":
                if rest.startswith("["):
                    inner = rest.strip("[]")
                    meta["members"] = [
                        _strip_q(x) for x in inner.split(",") if _strip_q(x)
                    ]
                    section = None
                elif rest == "":
                    items, i = read_dash_list(i + 1)
                    meta["members"] = items
                    section = None
                    continue
                else:
                    section = None
            elif key not in ("depends", "cycle_policy"):
                section = None
            i += 1
            continue

        if section == "depends":
            m = re.match(r"^  ([A-Za-z0-9_]+):\s*(.*)$", line)
            if m:
                sub, rest = m.group(1), m.group(2).strip()
                if sub in ("required", "recommended", "ignore_for_order"):
                    if rest.startswith("["):
                        inner = rest.strip("[]")
                        meta["depends"][sub] = [
                            _strip_q(x) for x in inner.split(",") if _strip_q(x)
                        ]
                    else:
                        items, i = read_dash_list(i + 1)
                        meta["depends"][sub] = items
                        continue
                i += 1
                continue

        if section == "cycle_policy":
            m = re.match(r"^  ([A-Za-z0-9_]+):\s*(.*)$", line)
            if m:
                sub, rest = m.group(1), m.group(2).strip()
                if sub == "install_before":
                    if rest.startswith("["):
                        inner = rest.strip("[]")
                        meta["cycle_policy"]["install_before"] = [
                            _strip_q(x) for x in inner.split(",") if _strip_q(x)
                        ]
                    else:
                        items, i = read_dash_list(i + 1)
                        meta["cycle_policy"]["install_before"] = items
                        continue
                i += 1
                continue

        i += 1
    return meta


def load_ports(search_dirs: list[Path]) -> dict[str, dict]:
    ports: dict[str, dict] = {}
    for d in search_dirs:
        if not d.is_dir():
            continue
        for meta_path in d.glob("*/meta.yaml"):
            meta = parse_meta(meta_path)
            name = meta["name"]
            meta["_dir"] = str(meta_path.parent)
            # First dir wins (ALPS_PORTS before share).
            if name not in ports:
                ports[name] = meta
    return ports


def sccs(nodes: set[str], edges: dict[str, set[str]]) -> list[list[str]]:
    index = 0
    stack: list[str] = []
    onstack: set[str] = set()
    indices: dict[str, int] = {}
    lowlink: dict[str, int] = {}
    out: list[list[str]] = []

    def connect(v: str) -> None:
        nonlocal index
        indices[v] = index
        lowlink[v] = index
        index += 1
        stack.append(v)
        onstack.add(v)
        for w in edges.get(v, ()):
            if w not in indices:
                connect(w)
                lowlink[v] = min(lowlink[v], lowlink[w])
            elif w in onstack:
                lowlink[v] = min(lowlink[v], indices[w])
        if lowlink[v] == indices[v]:
            comp: list[str] = []
            while True:
                w = stack.pop()
                onstack.discard(w)
                comp.append(w)
                if w == v:
                    break
            out.append(comp)

    for n in nodes:
        if n not in indices:
            connect(n)
    return out


def can_reach(
    src: str,
    dst: str,
    edges: dict[str, set[str]],
    *,
    banned: tuple[str, str] | None = None,
) -> bool:
    stack = [src]
    seen: set[str] = set()
    while stack:
        n = stack.pop()
        if n == dst:
            return True
        if n in seen:
            continue
        seen.add(n)
        for d in edges.get(n, ()):
            if banned and (n, d) == banned:
                continue
            if d not in seen:
                stack.append(d)
    return False


def resolve(target: str, ports: dict[str, dict]) -> tuple[list[str], list[str]]:
    if target not in ports:
        raise SystemExit(f"no port for {target}")

    warnings: list[str] = []

    # Closure via all dep kinds (still discover ignore targets).
    graph_all: dict[str, list[tuple[str, str]]] = {}
    for name, meta in ports.items():
        deps: list[tuple[str, str]] = []
        for d in meta["depends"].get("required") or []:
            deps.append((d, "required"))
        for d in meta["depends"].get("recommended") or []:
            deps.append((d, "recommended"))
        for d in meta.get("members") or []:
            deps.append((d, "member"))
        graph_all[name] = [(d, k) for d, k in deps if d in ports]

    seen: set[str] = set()
    stack = [target]
    while stack:
        n = stack.pop()
        if n in seen:
            continue
        seen.add(n)
        for d, _ in graph_all.get(n, []):
            stack.append(d)
    nodes = seen

    effective: dict[str, set[str]] = {n: set() for n in nodes}
    kinds: dict[tuple[str, str], str] = {}
    for pkg in nodes:
        ignore = set(ports[pkg]["depends"].get("ignore_for_order") or [])
        for dep, kind in graph_all.get(pkg, []):
            if dep not in nodes:
                continue
            if dep in ignore:
                warnings.append(f"ignore_for_order: {pkg} ↛ {dep}")
                continue
            effective[pkg].add(dep)
            kinds[(pkg, dep)] = kind

    def cyclic_comps() -> list[list[str]]:
        return [
            c
            for c in sccs(nodes, effective)
            if len(c) > 1 or (len(c) == 1 and c[0] in effective.get(c[0], ()))
        ]

    # Drop recommended edges inside cycles.
    for _ in range(64):
        comps = cyclic_comps()
        if not comps:
            break
        dropped = False
        for comp in comps:
            cs = set(comp)
            for pkg in comp:
                for dep in list(effective[pkg]):
                    if dep in cs and kinds.get((pkg, dep)) == "recommended":
                        effective[pkg].discard(dep)
                        warnings.append(f"cycle: dropped recommended {pkg} → {dep}")
                        dropped = True
        if not dropped:
            break

    # Rebuild-style breaks: earlier→later when later still reaches earlier.
    for _ in range(64):
        comps = cyclic_comps()
        if not comps:
            break
        dropped = False
        for comp in comps:
            cs = set(comp)
            sub = {n: {d for d in effective[n] if d in cs} for n in cs}
            candidates: list[tuple[int, int, str, str]] = []
            for pkg in comp:
                before = set(
                    ports[pkg].get("cycle_policy", {}).get("install_before") or []
                )
                for dep in list(effective[pkg]):
                    if dep not in cs:
                        continue
                    po = int(ports[pkg].get("book_order", 10**9))
                    do = int(ports[dep].get("book_order", 10**9))
                    if dep in before and can_reach(dep, pkg, sub, banned=(pkg, dep)):
                        candidates.append((0, po, pkg, dep))
                    elif po < do and can_reach(dep, pkg, sub, banned=(pkg, dep)):
                        candidates.append((1, po, pkg, dep))
            candidates.sort()
            for _, _, pkg, dep in candidates:
                if dep in effective[pkg]:
                    effective[pkg].discard(dep)
                    warnings.append(
                        f"cycle_break: {pkg} before {dep} (reverse path exists)"
                    )
                    dropped = True
                    break
            if dropped:
                break
        if not dropped:
            for comp in comps:
                cs = set(comp)
                edges = sorted(
                    (
                        (int(ports[pkg].get("book_order", 10**9)), pkg, dep)
                        for pkg in comp
                        for dep in effective[pkg]
                        if dep in cs
                    )
                )
                if edges:
                    _, pkg, dep = edges[0]
                    effective[pkg].discard(dep)
                    warnings.append(
                        f"fallback: dropped {pkg} → {dep} in {sorted(comp)}"
                    )
                    dropped = True
                    break
        if not dropped:
            break

    still = cyclic_comps()
    if still:
        raise SystemExit(f"unresolvable dependency cycles: {still}")

    indeg = {n: 0 for n in nodes}
    rev: dict[str, list[str]] = defaultdict(list)
    for pkg, deps in effective.items():
        for dep in deps:
            indeg[pkg] += 1
            rev[dep].append(pkg)

    ready = sorted(
        [n for n in nodes if indeg[n] == 0],
        key=lambda n: (int(ports[n].get("book_order", 10**9)), n),
    )
    order: list[str] = []
    while ready:
        n = ready.pop(0)
        order.append(n)
        for m in rev.get(n, []):
            indeg[m] -= 1
            if indeg[m] == 0:
                ready.append(m)
        ready.sort(key=lambda x: (int(ports[x].get("book_order", 10**9)), x))

    if len(order) != len(nodes):
        raise SystemExit("dependency toposort incomplete")

    pos = {n: i for i, n in enumerate(order)}
    for pkg, deps in effective.items():
        for dep in deps:
            if pos[dep] > pos[pkg]:
                raise SystemExit(
                    f"order bug: {pkg} before dependency {dep}"
                )
    return order, warnings


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="ALPS dependency install planner")
    ap.add_argument("package")
    ap.add_argument(
        "--ports-dir",
        action="append",
        default=[],
        help="Directory containing <name>/meta.yaml (repeatable; first wins)",
    )
    ap.add_argument("--warn", action="store_true", help="Print cycle-break warnings to stderr")
    args = ap.parse_args(argv)
    dirs = [Path(p) for p in args.ports_dir] or [
        Path("/var/lib/alps/ports"),
        Path("/usr/share/alps/ports"),
    ]
    ports = load_ports(dirs)
    order, warnings = resolve(args.package, ports)
    if args.warn:
        for w in warnings:
            print(w, file=sys.stderr)
    for name in order:
        print(name)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
