#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/tool/compute_version.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export HOME="$TMP_DIR/home"
export GIT_AUTHOR_NAME="Test User"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test User"
export GIT_COMMITTER_EMAIL="test@example.com"
mkdir -p "$HOME"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected '$expected', got '$actual'"
  fi
}

assert_file_contains() {
  local file="$1"
  local needle="$2"
  local label="$3"
  if ! grep -Fq -- "$needle" "$file"; then
    fail "$label: '$needle' not found in $file"
  fi
}

test -x "$SCRIPT" || fail "tool/compute_version.sh must exist and be executable"

REPO="$TMP_DIR/repo"
mkdir -p "$REPO"
git -C "$REPO" init -b main >/dev/null
echo "one" > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" commit -m "c1" >/dev/null
git -C "$REPO" tag v0.2.8

echo "two" > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" commit -m "c2" >/dev/null
git -C "$REPO" tag v0.2.9

# Tagged HEAD should return the exact tag version on push.
OUT_FILE="$TMP_DIR/out_tagged"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_FILE" bash "$SCRIPT" 0.2 push "")"
assert_eq "$GOT" "0.2.9" "tagged HEAD push stdout"
assert_file_contains "$OUT_FILE" "tag=v0.2.9" "tagged HEAD push tag"
assert_file_contains "$OUT_FILE" "name=0.2.9" "tagged HEAD push name"
assert_file_contains "$OUT_FILE" "number=10" "tagged HEAD push number"

# Untagged commit after v0.2.8 and v0.2.9.
echo "three" > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" commit -m "c3" >/dev/null
SHA7="$(git -C "$REPO" rev-parse HEAD | cut -c1-7)"

OUT_PUSH="$TMP_DIR/out_push"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_PUSH" bash "$SCRIPT" 0.2 push "")"
assert_eq "$GOT" "0.2.10" "push on main stdout"
assert_file_contains "$OUT_PUSH" "tag=v0.2.10" "push on main tag"
assert_file_contains "$OUT_PUSH" "name=0.2.10" "push on main name"
assert_file_contains "$OUT_PUSH" "number=11" "push on main number"

OUT_PR="$TMP_DIR/out_pr"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_PR" bash "$SCRIPT" 0.2 pull_request 12)"
assert_eq "$GOT" "0.2.9+pr12.${SHA7}" "pull_request 12 stdout"
assert_file_contains "$OUT_PR" "name=0.2.9+pr12.${SHA7}" "pull_request 12 name"
assert_file_contains "$OUT_PR" "number=10" "pull_request 12 number"

# Different series (1.0) with a decoy tag whose non-escaped dot would match 1a0.
git -C "$REPO" tag v1a0.99
git -C "$REPO" tag v1.0.3
echo "four" > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" commit -m "c4" >/dev/null
SHA7_SERIES="$(git -C "$REPO" rev-parse HEAD | cut -c1-7)"

OUT_SERIES_PUSH="$TMP_DIR/out_series_push"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_SERIES_PUSH" bash "$SCRIPT" 1.0 push "")"
assert_eq "$GOT" "1.0.4" "series 1.0 push ignores decoy v1a0.99"
assert_file_contains "$OUT_SERIES_PUSH" "tag=v1.0.4" "series 1.0 tag"

OUT_SERIES_PR="$TMP_DIR/out_series_pr"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_SERIES_PR" bash "$SCRIPT" 1.0 pull_request 7)"
assert_eq "$GOT" "1.0.3+pr7.${SHA7_SERIES}" "series 1.0 pull_request 7"

# Series without any tags yet.
GOT="$(cd "$REPO" && bash "$SCRIPT" 3.1 push "")"
assert_eq "$GOT" "3.1.0" "untagged series push"
GOT="$(cd "$REPO" && bash "$SCRIPT" 3.1 pull_request 4)"
assert_eq "$GOT" "3.1.0+pr4.${SHA7_SERIES}" "untagged series pull_request"

# Dirty Nix flake version metadata checks.
FLAKE="$REPO_ROOT/flake.nix"
assert_file_contains "$FLAKE" 'self.dirtyRev' "flake uses dirtyRev"
assert_file_contains "$FLAKE" 'lib.removeSuffix "-dirty"' "flake strips -dirty suffix"
if grep -Fq '(self ? rev) && (self ? lastModified)' "$FLAKE"; then
  fail "flake commitTimestamp must not require self ? rev"
fi
assert_file_contains "$FLAKE" 'if self ? lastModified then self.lastModified else 0' "flake uses lastModified for dirty builds"

if command -v nix >/dev/null 2>&1; then
  EVAL_OUT="$(nix eval --impure --expr "
    let
      f = import $FLAKE;
    in \"ok\"
  ")"
  echo "nix eval sanity: $EVAL_OUT"
fi

# Source version markers and CI integration.
assert_file_contains "$REPO_ROOT/pubspec.yaml" 'version: 0.2.0-dev' "pubspec dev version"
assert_file_contains "$REPO_ROOT/rust/Cargo.toml" 'version = "0.2.0-dev"' "Cargo.toml dev version"
assert_file_contains "$REPO_ROOT/.github/workflows/release.yml" 'tool/compute_version.sh' "release.yml calls compute_version.sh"

echo "OK: compute_version_test.sh passed"
