#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

file="$tmp/Repultion-linux-x64.tar.gz"
mkdir -p "$tmp/bundle"/{lib,data}
touch "$tmp/bundle"/{repultion,data/icudtl.dat,lib/lib{agy_core,cnativeapi,flutter_linux_gtk,app}.so}
tar -czf "$file" -C "$tmp/bundle" .

for version in 0.3 0.3.3; do
  bash tool/prepare_arch.sh "v$version" "$tmp"
  pkg="$tmp/repultion-bin-$version-1-x86_64.pkg.tar.zst"
  [[ -s "$pkg" ]]
  info=$(zstd -dc "$pkg" | tar -xOf - .PKGINFO)
  grep -Fxq "pkgname = repultion-bin" <<< "$info"
  grep -Fxq "pkgver = $version-1" <<< "$info"
  grep -Fxq "arch = x86_64" <<< "$info"
  expected_license=$([[ $version == 0.3 ]] && echo AGPL-3.0-only || echo GPL-3.0-only)
  grep -Fxq "license = $expected_license" <<< "$info"
  listing=$(zstd -dc "$pkg" | tar -tf -)
  for entry in .PKGINFO .MTREE opt/repultion/repultion usr/bin/repultion usr/share/applications/dev.gitveu.repultion.desktop usr/share/icons/hicolor/scalable/apps/dev.gitveu.repultion.svg; do
    grep -Fxq "$entry" <<< "$listing" || { echo "Missing $entry in $pkg" >&2; exit 1; }
  done
done

if bash tool/prepare_arch.sh v0.3-beta "$tmp"; then exit 1; fi
tar -czf "$file" -C "$tmp/bundle" ./data
if bash tool/prepare_arch.sh v0.3 "$tmp"; then exit 1; fi
echo "OK: prepare_arch_test.sh passed"
