#!/usr/bin/env bash
set -euo pipefail

ORIG_PWD="$PWD"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARGS=()
for arg in "$@"; do
  if [[ "$arg" = /* ]]; then
    ARGS+=("$arg")
  else
    ARGS+=("$ORIG_PWD/$arg")
  fi
done
cd "$ROOT"

exec python3 - ${ARGS[@]+"${ARGS[@]}"} <<'PY'
from pathlib import Path
import re
import sys
from urllib.parse import unquote

FENCE_RE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
INLINE_CODE_RE = re.compile(r"(`+)(?:(?!\1).)+?\1")
MD_LINK_RE = re.compile(r"\]\(\s*(<[^>]+>|[^)\s]+)(?:\s+(?:\"[^\"]*\"|'[^']*'|\([^)]*\)))?\s*\)")
HTML_ATTR_RE = re.compile(r"""\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)')""", re.IGNORECASE)


def collect_markdown_files(args: list[str]) -> list[Path]:
    if args:
        return [Path(a) for a in args]
    files = sorted(Path(".").glob("README*.md"))
    files.extend(sorted(Path(".").glob("CONTRIBUTING*.md")))
    files.extend(sorted(Path("tool/gentoo").glob("README*.md")))
    docs_dir = Path("docs")
    if docs_dir.is_dir():
        files.extend(sorted(docs_dir.rglob("*.md")))
    return [p for p in files if p.is_file()]


def should_skip(target: str) -> bool:
    if not target or target.startswith("#"):
        return True
    lower = target.lower()
    return lower.startswith(("http://", "https://", "mailto:", "data:"))


def strip_fragment_and_query(target: str) -> str:
    cut = len(target)
    for sep in ("#", "?"):
        idx = target.find(sep)
        if idx != -1 and idx < cut:
            cut = idx
    return unquote(target[:cut])


def check_file(md_path: Path) -> tuple[int, list[str]]:
    checked = 0
    errors: list[str] = []
    fence_char = ""
    fence_len = 0

    for lineno, raw_line in enumerate(md_path.read_text(encoding="utf-8").splitlines(), 1):
        fence_match = FENCE_RE.match(raw_line)
        if fence_match:
            marker = fence_match.group(1)
            if not fence_char:
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                fence_char = ""
                fence_len = 0
            continue
        if fence_char:
            continue

        line = INLINE_CODE_RE.sub("", raw_line)
        targets = [m.group(1).strip("<>") for m in MD_LINK_RE.finditer(line)]
        targets.extend(m.group(1) or m.group(2) for m in HTML_ATTR_RE.finditer(line))

        for raw_target in targets:
            target = raw_target.strip()
            if should_skip(target):
                continue
            rel = strip_fragment_and_query(target)
            if not rel:
                continue
            checked += 1
            resolved = md_path.parent / rel
            if not resolved.exists():
                errors.append(f"{md_path}:{lineno}: broken link: {raw_target}")

    return checked, errors


def main() -> int:
    files = collect_markdown_files(sys.argv[1:])
    total_checked = 0
    all_errors: list[str] = []

    for md_path in files:
        if not md_path.is_file():
            all_errors.append(f"{md_path}: file not found")
            continue
        checked, errors = check_file(md_path)
        total_checked += checked
        all_errors.extend(errors)

    if all_errors:
        for err in all_errors:
            print(err, file=sys.stderr)
        print(
            f"Found {len(all_errors)} error(s) across {len(files)} file(s) "
            f"({total_checked} relative link(s) checked).",
            file=sys.stderr,
        )
        return 1

    print(f"OK: {total_checked} relative link(s) checked across {len(files)} file(s).")
    return 0


raise SystemExit(main())
PY
