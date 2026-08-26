#!/usr/bin/env python3
"""ALPS fuzzy port / command search (stdlib only).

Ranks ports by exact / prefix / substring / typo-tolerant similarity
(difflib + lightweight Levenshtein), and reports install status.

Used by: ``alps search``, ``alps info`` suggestions, unknown-command hints.
"""

from __future__ import annotations

import argparse
import difflib
import re
import sys
from pathlib import Path

ALPS_COMMANDS = (
    "install",
    "fetch",
    "plan",
    "remove",
    "clean",
    "sync",
    "self-update",
    "search",
    "list",
    "info",
    "bootscript",
    "unit",
    "run-port",
    "help",
)


def _levenshtein(a: str, b: str) -> int:
    """Classic edit distance; fine for short package names."""
    if a == b:
        return 0
    if not a:
        return len(b)
    if not b:
        return len(a)
    # Prefer shorter string as columns
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            ins = cur[j - 1] + 1
            delete = prev[j] + 1
            sub = prev[j - 1] + (ca != cb)
            cur.append(min(ins, delete, sub))
        prev = cur
    return prev[-1]


def _ratio(a: str, b: str) -> float:
    if not a and not b:
        return 1.0
    if not a or not b:
        return 0.0
    # Blend SequenceMatcher (good for typos) with edit distance.
    sm = difflib.SequenceMatcher(None, a, b).ratio()
    dist = _levenshtein(a, b)
    lev = 1.0 - (dist / max(len(a), len(b)))
    return 0.55 * sm + 0.45 * lev


def _is_subsequence(needle: str, hay: str) -> bool:
    """True if all chars of needle appear in order in hay (e.g. wgt → wget)."""
    it = iter(hay)
    return all(ch in it for ch in needle)


def _is_adjacent_transpose(a: str, b: str) -> bool:
    if len(a) != len(b):
        return False
    diffs = [i for i in range(len(a)) if a[i] != b[i]]
    if len(diffs) != 2:
        return False
    i, j = diffs
    return j == i + 1 and a[i] == b[j] and a[j] == b[i]


def _len_penalty(query: str, name: str) -> float:
    """Prefer similar-length names for typo matches (libpls→libpsl not libplasma)."""
    return float(min(abs(len(query) - len(name)) * 40, 160))


def score_name(query: str, name: str) -> float:
    """Higher is better. Typical useful hits are ≥ ~200."""
    q = query.casefold().strip()
    n = name.casefold()
    if not q:
        return 0.0
    if q == n:
        return 1000.0
    if n.startswith(q):
        return 900.0 - min(len(n) - len(q), 80)
    if q in n:
        return 750.0 - min(n.find(q), 50)
    # hyphen/underscore token prefix (careful: avoid libpls → alsa-lib via "lib")
    tokens = re.split(r"[-_.]+", n)
    for t in tokens:
        if not t:
            continue
        if t.startswith(q):
            return 650.0 - _len_penalty(q, n)
        # Query extends a substantial token (typo on suffix), not a tiny prefix.
        if q.startswith(t) and len(t) >= 4 and len(q) <= len(t) + 4:
            return 620.0 - _len_penalty(q, n)
    pen = _len_penalty(q, n)
    if abs(len(q) - len(n)) <= 1 and len(q) >= 4:
        dist = _levenshtein(q, n)
        if dist == 1:
            return 780.0
        if _is_adjacent_transpose(q, n):
            return 760.0
    r = _ratio(q, n)
    # Subsequence only when names are already somewhat similar (avoids wgt→webkitgtk).
    if _is_subsequence(q, n) and len(q) >= 3 and r >= 0.55:
        return 520.0 + 150.0 * r - pen
    if r >= 0.55:
        return 400.0 + 200.0 * r - pen
    if r >= 0.48:
        return 250.0 + 200.0 * r - pen
    return 0.0


def score_summary(query: str, summary: str) -> float:
    q = query.casefold().strip()
    s = summary.casefold()
    if not q or not s:
        return 0.0
    if q in s:
        return 120.0
    # word-ish overlap
    words = [w for w in re.split(r"[^a-z0-9]+", q) if len(w) >= 3]
    hit = sum(1 for w in words if w in s)
    return 40.0 * hit


def _read_meta_scalars(meta: Path) -> dict[str, str]:
    """Tiny YAML-ish scalar reader (same spirit as resolve_deps)."""
    out: dict[str, str] = {"version": "", "summary": "", "title": "", "section": ""}
    if not meta.is_file():
        return out
    try:
        text = meta.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return out
    # Fold folded summary lines: ``summary: foo\n  bar``
    summary_parts: list[str] = []
    in_summary = False
    for line in text.splitlines():
        if in_summary:
            if line.startswith("  ") or line.startswith("\t"):
                summary_parts.append(line.strip())
                continue
            in_summary = False
        m = re.match(r"^(version|title|section|summary):\s*(.*)$", line)
        if not m:
            continue
        key, val = m.group(1), m.group(2).strip().strip("\"'")
        if key == "summary":
            in_summary = True
            if val:
                summary_parts = [val]
            else:
                summary_parts = []
            continue
        out[key] = val
    if summary_parts:
        out["summary"] = " ".join(summary_parts)
    return out


def discover_ports(ports_dirs: list[Path]) -> dict[str, dict[str, str]]:
    """name → {version, summary, title, section, kind, path}."""
    found: dict[str, dict[str, str]] = {}
    for d in ports_dirs:
        if not d.is_dir():
            continue
        # Directory ports with meta.yaml
        for meta in d.glob("*/meta.yaml"):
            name = meta.parent.name
            info = _read_meta_scalars(meta)
            info["kind"] = "port"
            info["path"] = str(meta.parent)
            found[name] = info
        for archive in d.glob("*.alps.port"):
            name = archive.name[: -len(".alps.port")]
            if name not in found:
                found[name] = {
                    "version": "",
                    "summary": "",
                    "title": "",
                    "section": "",
                    "kind": "archive",
                    "path": str(archive),
                }
        for script in d.glob("*.port.sh"):
            name = script.name[: -len(".port.sh")]
            if name not in found:
                found[name] = {
                    "version": "",
                    "summary": "",
                    "title": "",
                    "section": "",
                    "kind": "legacy",
                    "path": str(script),
                }
    return found


def installed_set(installed_dir: Path) -> dict[str, dict[str, str]]:
    out: dict[str, dict[str, str]] = {}
    if not installed_dir.is_dir():
        return out
    for meta in installed_dir.glob("*.meta"):
        name = meta.stem
        version = ""
        when = ""
        try:
            for line in meta.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.startswith("version="):
                    version = line.split("=", 1)[1].strip()
                elif line.startswith("installed_at="):
                    when = line.split("=", 1)[1].strip()
        except OSError:
            pass
        out[name] = {"version": version, "installed_at": when}
    return out


def rank_ports(
    query: str,
    ports: dict[str, dict[str, str]],
    *,
    limit: int = 25,
    min_score: float = 200.0,
) -> list[tuple[float, str, dict[str, str]]]:
    scored: list[tuple[float, str, dict[str, str]]] = []
    for name, info in ports.items():
        s = score_name(query, name)
        s += score_summary(query, info.get("summary") or "")
        s += 0.5 * score_summary(query, info.get("title") or "")
        if s >= min_score:
            scored.append((s, name, info))
    scored.sort(key=lambda t: (-t[0], t[1]))
    if not scored:
        return []
    # Keep tight cluster around the best hit (git-like precision).
    top = scored[0][0]
    margin = 20.0 if top >= 500.0 else 60.0
    clustered = [t for t in scored if t[0] >= top - margin or t[0] >= 850.0]
    return clustered[:limit]


def suggest_commands(token: str, *, n: int = 5, cutoff: float = 0.45) -> list[str]:
    token = token.casefold().strip()
    if not token:
        return []
    # Also score aliases people might type
    aliases = {
        "selfupdate": "self-update",
        "update-self": "self-update",
        "self_update": "self-update",
        "systemd-unit": "unit",
        "systemd-units": "unit",
        "clear": "clean",
        "clear-cache": "clean",
        "rm": "remove",
        "uninstall": "remove",
        "find": "search",
        "show": "info",
        "status": "info",
        "ls": "list",
    }
    if token in aliases:
        return [aliases[token]]
    if token in ALPS_COMMANDS:
        return [token]
    close = difflib.get_close_matches(token, ALPS_COMMANDS, n=n, cutoff=cutoff)
    # Supplement with our ratio for short typos like "brnch"-style
    extras = []
    for cmd in ALPS_COMMANDS:
        if cmd in close:
            continue
        if score_name(token, cmd) >= 400:
            extras.append((score_name(token, cmd), cmd))
    extras.sort(reverse=True)
    for _, cmd in extras:
        if cmd not in close:
            close.append(cmd)
        if len(close) >= n:
            break
    return close[:n]


def format_table(
    rows: list[tuple[float, str, dict[str, str]]],
    installed: dict[str, dict[str, str]],
) -> str:
    if not rows:
        return ""
    lines = [
        f"{'STATUS':<10} {'NAME':<28} {'VERSION':<14} SUMMARY",
        f"{'------':<10} {'----':<28} {'-------':<14} -------",
    ]
    for _score, name, info in rows:
        if name in installed:
            status = "installed"
            ver = installed[name].get("version") or info.get("version") or "-"
        else:
            status = "available"
            ver = info.get("version") or "-"
        summary = (info.get("summary") or info.get("title") or "").strip()
        if len(summary) > 64:
            summary = summary[:61] + "..."
        lines.append(f"{status:<10} {name:<28} {ver:<14} {summary}")
    return "\n".join(lines) + "\n"


def cmd_search(args: argparse.Namespace) -> int:
    ports_dirs = [Path(p) for p in args.ports_dir]
    ports = discover_ports(ports_dirs)
    installed = installed_set(Path(args.installed_dir))
    query = " ".join(args.query).strip()
    if not query:
        print("usage: alps search <query>", file=sys.stderr)
        print(f"hint: {len(ports)} ports indexed", file=sys.stderr)
        return 2

    rows = rank_ports(query, ports, limit=args.limit, min_score=args.min_score)
    if not rows:
        # Fall back to difflib close matches on names alone
        names = sorted(ports)
        close = difflib.get_close_matches(query.casefold(), [n.casefold() for n in names], n=args.limit, cutoff=0.35)
        # map back to real casing
        fold = {n.casefold(): n for n in names}
        rows = []
        for c in close:
            real = fold.get(c)
            if real:
                rows.append((50.0, real, ports[real]))
        if not rows:
            print(f"No ports matching '{query}'.", file=sys.stderr)
            return 1

    sys.stdout.write(format_table(rows, installed))
    if args.verbose:
        print(f"# {len(rows)} hit(s) of {len(ports)} ports", file=sys.stderr)
    return 0


def cmd_suggest_cmd(args: argparse.Namespace) -> int:
    hits = suggest_commands(args.token, n=args.limit)
    for h in hits:
        print(h)
    return 0 if hits else 1


def cmd_suggest_pkg(args: argparse.Namespace) -> int:
    ports = discover_ports([Path(p) for p in args.ports_dir])
    rows = rank_ports(args.query, ports, limit=args.limit, min_score=args.min_score)
    if not rows:
        names = sorted(ports)
        for c in difflib.get_close_matches(args.query.casefold(), [n.casefold() for n in names], n=args.limit, cutoff=0.35):
            for n in names:
                if n.casefold() == c:
                    print(n)
                    break
        return 0
    for _s, name, _info in rows:
        print(name)
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="ALPS fuzzy port search")
    sub = ap.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("search", help="Search ports and print a status table")
    s.add_argument("query", nargs="+")
    s.add_argument("--ports-dir", action="append", default=[])
    s.add_argument("--installed-dir", default="/var/lib/alps/installed")
    s.add_argument("--limit", type=int, default=25)
    s.add_argument("--min-score", type=float, default=200.0)
    s.add_argument("-v", "--verbose", action="store_true")
    s.set_defaults(func=cmd_search)

    c = sub.add_parser("suggest-cmd", help="Suggest ALPS subcommands for a typo")
    c.add_argument("token")
    c.add_argument("--limit", type=int, default=5)
    c.set_defaults(func=cmd_suggest_cmd)

    p = sub.add_parser("suggest-pkg", help="Suggest package names for a typo")
    p.add_argument("query")
    p.add_argument("--ports-dir", action="append", default=[])
    p.add_argument("--limit", type=int, default=8)
    p.add_argument("--min-score", type=float, default=200.0)
    p.set_defaults(func=cmd_suggest_pkg)

    args = ap.parse_args(argv)
    if hasattr(args, "ports_dir") and not args.ports_dir:
        args.ports_dir = ["/var/lib/alps/ports", "/usr/share/alps/ports"]
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
