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
unset GITHUB_REF GITHUB_OUTPUT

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

# pull_request with empty PR_NUMBER.
OUT_PR_EMPTY="$TMP_DIR/out_pr_empty"
GOT="$(cd "$REPO" && GITHUB_OUTPUT="$OUT_PR_EMPTY" bash "$SCRIPT" 0.2 pull_request "")"
assert_eq "$GOT" "0.2.9+pr.${SHA7}" "pull_request empty PR_NUMBER stdout"
assert_file_contains "$OUT_PR_EMPTY" "name=0.2.9+pr.${SHA7}" "pull_request empty PR_NUMBER name"
assert_file_contains "$OUT_PR_EMPTY" "number=10" "pull_request empty PR_NUMBER number"

# workflow_dispatch on main vs feature branch, and push on feature branch.
OUT_WD_MAIN="$TMP_DIR/out_wd_main"
GOT="$(cd "$REPO" && GITHUB_REF="refs/heads/main" GITHUB_OUTPUT="$OUT_WD_MAIN" bash "$SCRIPT" 0.2 workflow_dispatch "")"
assert_eq "$GOT" "0.2.10" "workflow_dispatch on main stdout"
assert_file_contains "$OUT_WD_MAIN" "tag=v0.2.10" "workflow_dispatch on main tag"
assert_file_contains "$OUT_WD_MAIN" "number=11" "workflow_dispatch on main number"

OUT_WD_FEAT="$TMP_DIR/out_wd_feat"
GOT="$(cd "$REPO" && GITHUB_REF="refs/heads/fix/foo" GITHUB_OUTPUT="$OUT_WD_FEAT" bash "$SCRIPT" 0.2 workflow_dispatch "")"
assert_eq "$GOT" "0.2.9+dev.${SHA7}" "workflow_dispatch on feature branch stdout"
assert_file_contains "$OUT_WD_FEAT" "name=0.2.9+dev.${SHA7}" "workflow_dispatch on feature branch name"
assert_file_contains "$OUT_WD_FEAT" "number=10" "workflow_dispatch on feature branch number"

OUT_PUSH_FEAT="$TMP_DIR/out_push_feat"
GOT="$(cd "$REPO" && GITHUB_REF="refs/heads/fix/foo" GITHUB_OUTPUT="$OUT_PUSH_FEAT" bash "$SCRIPT" 0.2 push "")"
assert_eq "$GOT" "0.2.9+dev.${SHA7}" "push on feature branch stdout"
assert_file_contains "$OUT_PUSH_FEAT" "name=0.2.9+dev.${SHA7}" "push on feature branch name"

# Detached HEAD behaviour (untagged commit).
git -C "$REPO" checkout --detach HEAD >/dev/null 2>&1
GOT="$(cd "$REPO" && env -u GITHUB_REF bash "$SCRIPT" 0.2 push "")"
assert_eq "$GOT" "0.2.10" "detached HEAD local push without GITHUB_REF"
GOT="$(cd "$REPO" && bash "$SCRIPT" 0.2 pull_request 15)"
assert_eq "$GOT" "0.2.9+pr15.${SHA7}" "detached HEAD pull_request 15"
GOT="$(cd "$REPO" && GITHUB_REF="refs/heads/fix/foo" bash "$SCRIPT" 0.2 workflow_dispatch "")"
assert_eq "$GOT" "0.2.9+dev.${SHA7}" "detached HEAD workflow_dispatch on feature ref"
git -C "$REPO" checkout main >/dev/null 2>&1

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
RELEASE_YML="$REPO_ROOT/.github/workflows/release.yml"
assert_file_contains "$REPO_ROOT/pubspec.yaml" 'version: 0.3.0-dev' "pubspec dev version"
assert_file_contains "$REPO_ROOT/rust/Cargo.toml" 'version = "0.3.0-dev"' "Cargo.toml dev version"
assert_file_contains "$RELEASE_YML" 'tool/compute_version.sh' "release.yml calls compute_version.sh"

# Extract and execute the Build desktop app script from release.yml with a fake flutter binary.
FAKE_BIN="$TMP_DIR/bin"
BUILD_SCRIPT="$TMP_DIR/ci_build_step.sh"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/flutter" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@"
STUB
chmod +x "$FAKE_BIN/flutter"

awk '
  /- name: Build desktop app$/ { in_step=1; next }
  in_step && /^        run: \|$/ { in_run=1; next }
  in_run && /^          / { sub(/^          /, ""); print; next }
  in_run { exit }
' "$RELEASE_YML" > "$BUILD_SCRIPT"
test -s "$BUILD_SCRIPT" || fail "Could not extract Build desktop app run script from release.yml"

ARGS_REL="$(PATH="$FAKE_BIN:$PATH" PLATFORM=linux VERSION_NAME=0.2.10 VERSION_NUMBER=11 bash "$BUILD_SCRIPT")"
printf '%s\n' "$ARGS_REL" > "$TMP_DIR/args_rel"
assert_file_contains "$TMP_DIR/args_rel" "--build-name=0.2.10" "release build passes build-name"
assert_file_contains "$TMP_DIR/args_rel" "--build-number=11" "release build passes build-number"
assert_file_contains "$TMP_DIR/args_rel" "--dart-define=APP_VERSION=0.2.10" "release build passes APP_VERSION"

ARGS_PR="$(PATH="$FAKE_BIN:$PATH" PLATFORM=windows VERSION_NAME="0.2.9+pr12.${SHA7}" VERSION_NUMBER=10 bash "$BUILD_SCRIPT")"
printf '%s\n' "$ARGS_PR" > "$TMP_DIR/args_pr"
assert_file_contains "$TMP_DIR/args_pr" "--build-name=0.2.9" "PR build strips non-numeric +build from build-name"
assert_file_contains "$TMP_DIR/args_pr" "--build-number=10" "PR build passes explicit build-number"
assert_file_contains "$TMP_DIR/args_pr" "--dart-define=APP_VERSION=0.2.9+pr12.${SHA7}" "PR build passes full APP_VERSION"

ARGS_DEV="$(PATH="$FAKE_BIN:$PATH" PLATFORM=linux VERSION_NAME="0.2.9+dev.${SHA7}" VERSION_NUMBER=10 bash "$BUILD_SCRIPT")"
printf '%s\n' "$ARGS_DEV" > "$TMP_DIR/args_dev"
assert_file_contains "$TMP_DIR/args_dev" "--build-name=0.2.9" "dev build strips non-numeric +build from build-name"
assert_file_contains "$TMP_DIR/args_dev" "--build-number=10" "dev build passes explicit build-number"
assert_file_contains "$TMP_DIR/args_dev" "--dart-define=APP_VERSION=0.2.9+dev.${SHA7}" "dev build passes full APP_VERSION"

ARGS_NUM="$(PATH="$FAKE_BIN:$PATH" PLATFORM=linux VERSION_NAME="0.2.9+42" VERSION_NUMBER=10 bash "$BUILD_SCRIPT")"
printf '%s\n' "$ARGS_NUM" > "$TMP_DIR/args_num"
assert_file_contains "$TMP_DIR/args_num" "--build-name=0.2.9+42" "numeric +build keeps build-name"
assert_file_contains "$TMP_DIR/args_num" "--dart-define=APP_VERSION=0.2.9+42" "numeric +build passes APP_VERSION"
if grep -Fq -- "--build-number" "$TMP_DIR/args_num"; then
  fail "numeric +build must not pass --build-number: $(cat "$TMP_DIR/args_num")"
fi

# Inno Setup strips +build metadata before -prerelease for numeric VersionInfoVersion.
assert_file_contains "$REPO_ROOT/windows/installer/repultion.iss" '#if Pos("+", AppVersion) > 0' "repultion.iss strips +build first"
assert_file_contains "$REPO_ROOT/windows/installer/repultion.iss" '#if Pos("-", _VersionNoBuild) > 0' "repultion.iss strips -prerelease after +build"

# Extract and execute the Publish the tested main commit script from release.yml.
PUBLISH_SCRIPT="$TMP_DIR/ci_publish_step.sh"
awk '
  /- name: Publish the tested main commit$/ { in_step=1; next }
  in_step && /^        run: \|$/ { in_run=1; next }
  in_run && /^          / { sub(/^          /, ""); print; next }
  in_run { exit }
' "$RELEASE_YML" | sed 's|\${{ needs\.desktop\.outputs\.tag }}|$RELEASE_TAG|g' > "$PUBLISH_SCRIPT"
test -s "$PUBLISH_SCRIPT" || fail "Could not extract Publish the tested main commit run script from release.yml"

PUB_REPO="$TMP_DIR/pub_repo"
mkdir -p "$PUB_REPO/dist"
git -C "$PUB_REPO" init -b main >/dev/null
echo "one" > "$PUB_REPO/a.txt"
git -C "$PUB_REPO" add a.txt
git -C "$PUB_REPO" commit -m "c1" >/dev/null
git -C "$PUB_REPO" tag v0.2.9
PUB_C1="$(git -C "$PUB_REPO" rev-parse HEAD)"
echo "two" > "$PUB_REPO/a.txt"
git -C "$PUB_REPO" add a.txt
git -C "$PUB_REPO" commit -m "c2" >/dev/null
PUB_C2="$(git -C "$PUB_REPO" rev-parse HEAD)"
for asset in Repultion-linux-x64.tar.gz repultion-gentoo.zip repultion-bin-0.2.10-1-x86_64.pkg.tar.zst repultion-bin-1.0.1-1-x86_64.pkg.tar.zst Repultion-windows-x64.zip Repultion-windows-x64-setup.exe; do
  echo "data" > "$PUB_REPO/dist/$asset"
done

GH_LOG="$TMP_DIR/gh.log"
cat > "$FAKE_BIN/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
if [[ "$1" == "api" ]]; then
  echo "$FAKE_MAIN_SHA"
  exit 0
fi
if [[ "$1" == "release" && "$2" == "view" ]]; then
  exit 1
fi
exit 0
STUB
chmod +x "$FAKE_BIN/gh"

rm -f "$GH_LOG"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=0.2 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v0.2.10 GH_LOG="$GH_LOG" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
assert_file_contains "$GH_LOG" "release create v0.2.10" "publish creates new tag v0.2.10"
assert_file_contains "$GH_LOG" "repultion-gentoo.zip" "publish includes the Gentoo overlay"
assert_file_contains "$GH_LOG" "repultion-bin-0.2.10-1-x86_64.pkg.tar.zst" "publish includes the Arch package"
assert_file_contains "$PUB_REPO/dist/SHA256SUMS" "  repultion-gentoo.zip" "publish checksums the Gentoo overlay"
assert_file_contains "$PUB_REPO/dist/SHA256SUMS" "  repultion-bin-0.2.10-1-x86_64.pkg.tar.zst" "publish checksums the Arch package"

git -C "$PUB_REPO" tag v0.2.10 "$PUB_C2"
rm -f "$GH_LOG"
PUB_OUT="$(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=0.2 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C1" FAKE_MAIN_SHA="$PUB_C1" RELEASE_TAG=v0.2.12 GH_LOG="$GH_LOG" bash -euo pipefail "$PUBLISH_SCRIPT")"
if [[ -f "$GH_LOG" ]] && grep -Fq "release create" "$GH_LOG"; then
  fail "publish must skip ancestor commit covered by newer tag v0.2.10"
fi
printf '%s\n' "$PUB_OUT" > "$TMP_DIR/pub_out"
assert_file_contains "$TMP_DIR/pub_out" "already includes this commit" "publish hits merge-base ancestor guard"

rm -f "$GH_LOG"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=0.2 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v0.2.9 GH_LOG="$GH_LOG" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
if [[ -f "$GH_LOG" ]] && grep -Fq "release create" "$GH_LOG"; then
  fail "publish must skip stale tag when latest tag already points to main HEAD"
fi

# Verify DESKTOP_SERIES regex escapes dots in publish (decoy v1a0.99 must not match series 1.0).
git -C "$PUB_REPO" tag v1a0.99 "$PUB_C2"
rm -f "$GH_LOG"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
assert_file_contains "$GH_LOG" "release create v1.0.1" "publish series 1.0 ignores decoy v1a0.99"

# Direct check of the SERIES_RE + awk filter extracted from PUBLISH_SCRIPT
# (git tag -l would otherwise drop v1a0.99 before awk runs).
series_re_line="$(grep -F 'series_re=' "$PUBLISH_SCRIPT")"
awk_line="$(grep -F 'SERIES_RE=' "$PUBLISH_SCRIPT")"
test -n "$series_re_line" || fail "Could not find series_re line in publish script"
test -n "$awk_line" || fail "Could not find SERIES_RE line in publish script"
awk_cmd="$(printf 'series="$DESKTOP_SERIES"\n%s\n%s\nprintf "%%s\\n" "$latest_tag"\n' "$series_re_line" "$awk_line")"
FILTERED_DECOY="$(printf 'v1a0.99\n' | DESKTOP_SERIES=1.0 bash -euo pipefail -c 'git() { cat; }; eval "$1"' _ "$awk_cmd")"
assert_eq "$FILTERED_DECOY" "" "SERIES_RE awk rejects decoy v1a0.99"
FILTERED_MATCH="$(printf 'v1a0.99\nv1.0.1\n' | DESKTOP_SERIES=1.0 bash -euo pipefail -c 'git() { cat; }; eval "$1"' _ "$awk_cmd")"
assert_eq "$FILTERED_MATCH" "v1.0.1" "SERIES_RE awk accepts v1.0.1 and rejects v1a0.99"

# Verify MINISIGN_SECRET_KEY normalization and Ed25519 structural validation in publish.
MINISIGN_LOG="$TMP_DIR/minisign.log"
cat > "$FAKE_BIN/sudo" <<'STUB'
#!/usr/bin/env bash
echo "sudo $*" >> "$MINISIGN_LOG"
exit 0
STUB
cat > "$FAKE_BIN/minisign" <<'STUB'
#!/usr/bin/env bash
key_path=""
out_path=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -s) key_path="$2"; shift 2 ;;
    -x) out_path="$2"; shift 2 ;;
    *) shift ;;
  esac
done
IFS= read -r pass_in || true
echo "key_lines=$(wc -l < "$key_path" | tr -d '[:space:]')" >> "$MINISIGN_LOG"
echo "line1=$(sed -n '1p' "$key_path")" >> "$MINISIGN_LOG"
echo "pass=$pass_in" >> "$MINISIGN_LOG"
printf 'untrusted comment: signature\nFAKE_SIG\n' > "$out_path"
exit 0
STUB
chmod +x "$FAKE_BIN/sudo" "$FAKE_BIN/minisign"

# Construct synthetic 158-byte Ed25519 secret key ("Ed" + "Sc" + 154 zero bytes),
# 42-byte public key ("Ed" + 40 zero bytes), and 158-byte non-Ed25519 key ("PQ" + 156 zero bytes).
VALID_ED_B64="$({ printf 'EdSc'; dd if=/dev/zero bs=1 count=154 2>/dev/null; } | base64 | tr -d '\r\n')"
PUB_ED_B64="$({ printf 'Ed'; dd if=/dev/zero bs=1 count=40 2>/dev/null; } | base64 | tr -d '\r\n')"
PQ_BAD_B64="$({ printf 'PQSc'; dd if=/dev/zero bs=1 count=154 2>/dev/null; } | base64 | tr -d '\r\n')"

# 1) CRLF 2-line key with surrounding blank lines and CRLF password.
CRLF_KEY="$(printf '\r\n\r\nuntrusted comment: test key\r\n%s\r\n\r\n' "$VALID_ED_B64")"
rm -f "$GH_LOG" "$MINISIGN_LOG" "$PUB_REPO/dist/SHA256SUMS.minisig"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" MINISIGN_LOG="$MINISIGN_LOG" MINISIGN_SECRET_KEY="$CRLF_KEY" MINISIGN_PASSWORD="$(printf 'secret-pw\r')" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
assert_file_contains "$MINISIGN_LOG" "key_lines=2" "CRLF Ed25519 key normalizes to 2 lines"
assert_file_contains "$MINISIGN_LOG" "line1=untrusted comment: test key" "CRLF key keeps comment line"
assert_file_contains "$MINISIGN_LOG" "pass=secret-pw" "CRLF password strips trailing CR"
assert_file_contains "$GH_LOG" "SHA256SUMS.minisig" "publish uploads SHA256SUMS.minisig"

# 2) Single-line raw base64 Ed25519 key (missing untrusted comment line).
rm -f "$GH_LOG" "$MINISIGN_LOG" "$PUB_REPO/dist/SHA256SUMS.minisig"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" MINISIGN_LOG="$MINISIGN_LOG" MINISIGN_SECRET_KEY="$VALID_ED_B64" MINISIGN_PASSWORD="pw" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
assert_file_contains "$MINISIGN_LOG" "key_lines=2" "single-line Ed25519 key gets comment line prepended"
assert_file_contains "$MINISIGN_LOG" "line1=untrusted comment: minisign secret key" "single-line key uses default comment"

# 3) Base64-wrapped 2-line .key file.
WRAPPED_KEY="$(printf 'untrusted comment: wrapped key\n%s\n' "$VALID_ED_B64" | base64 | tr -d '\r\n')"
rm -f "$GH_LOG" "$MINISIGN_LOG" "$PUB_REPO/dist/SHA256SUMS.minisig"
(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" MINISIGN_LOG="$MINISIGN_LOG" MINISIGN_SECRET_KEY="$WRAPPED_KEY" MINISIGN_PASSWORD="pw" bash -euo pipefail "$PUBLISH_SCRIPT" >/dev/null)
assert_file_contains "$MINISIGN_LOG" "line1=untrusted comment: wrapped key" "base64-wrapped .key file is unwrapped"

# 4) 42-byte public key (.pub) fails before sudo/minisign with clear diagnostic.
rm -f "$GH_LOG" "$MINISIGN_LOG"
set +e
PUB_KEY_ERR="$(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" MINISIGN_LOG="$MINISIGN_LOG" MINISIGN_SECRET_KEY="$(printf 'untrusted comment: pub\n%s\n' "$PUB_ED_B64")" bash -euo pipefail "$PUBLISH_SCRIPT" 2>&1)"
PUB_KEY_RC=$?
set -e
test "$PUB_KEY_RC" -ne 0 || fail "public key in MINISIGN_SECRET_KEY must fail"
test ! -f "$MINISIGN_LOG" || fail "public key failure must abort before sudo/minisign"
printf '%s\n' "$PUB_KEY_ERR" > "$TMP_DIR/pub_key_err"
assert_file_contains "$TMP_DIR/pub_key_err" "42-byte minisign PUBLIC key" "public key error explains mistake"

# 5) Non-Ed25519 (e.g. SLH-DSA / minisign 0.12+ without -E) fails before sudo/minisign without leaking key material.
rm -f "$GH_LOG" "$MINISIGN_LOG"
set +e
PQ_KEY_ERR="$(cd "$PUB_REPO" && PATH="$FAKE_BIN:$PATH" DESKTOP_SERIES=1.0 GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$PUB_C2" FAKE_MAIN_SHA="$PUB_C2" RELEASE_TAG=v1.0.1 GH_LOG="$GH_LOG" MINISIGN_LOG="$MINISIGN_LOG" MINISIGN_SECRET_KEY="$(printf 'untrusted comment: pq\n%s\n' "$PQ_BAD_B64")" bash -euo pipefail "$PUBLISH_SCRIPT" 2>&1)"
PQ_KEY_RC=$?
set -e
test "$PQ_KEY_RC" -ne 0 || fail "non-Ed25519 key in MINISIGN_SECRET_KEY must fail"
test ! -f "$MINISIGN_LOG" || fail "non-Ed25519 key failure must abort before sudo/minisign"
printf '%s\n' "$PQ_KEY_ERR" > "$TMP_DIR/pq_key_err"
assert_file_contains "$TMP_DIR/pq_key_err" "minisign -G -E" "non-Ed25519 error instructs using -E"
if grep -Fq "$PQ_BAD_B64" "$TMP_DIR/pq_key_err"; then
  fail "error output must never leak MINISIGN_SECRET_KEY contents"
fi

echo "OK: compute_version_test.sh passed"
