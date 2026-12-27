#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
file="$tmp/Repultion-linux-x64.tar.gz"
zip="$tmp/repultion-gentoo.zip"
mkdir -p "$tmp/bundle"/{lib,data}
touch "$tmp/bundle"/{repultion,data/icudtl.dat,lib/lib{agy_core,cnativeapi,flutter_linux_gtk,app}.so}
tar -czf "$file" -C "$tmp/bundle" .
cmp docs/images/repultion.svg tool/gentoo/dev-util/repultion-bin/files/repultion.svg

for version in 0.3 0.3.1; do
  bash tool/prepare_gentoo.sh "v$version" "$tmp"
  pkg=repultion/dev-util/repultion-bin
  [[ $(unzip -Z1 "$zip" '*.ebuild') == "$pkg/repultion-bin-$version.ebuild" ]]
  expected_license=$([[ $version == 0.3 ]] && echo AGPL-3 || echo GPL-3)
  unzip -p "$zip" "$pkg/repultion-bin-$version.ebuild" | grep -Fq "LICENSE=\"$expected_license "
  [[ $(unzip -p "$zip" repultion/profiles/repo_name) == repultion ]]
  read -r type name size b2 digest sha hash < <(unzip -p "$zip" "$pkg/Manifest")
  [[ "$type $name $size $b2 $sha" == "DIST repultion-bin-$version-linux-x64.tar.gz $(stat -c %s "$file") BLAKE2B SHA512" ]]
  echo "$digest  $file" | b2sum -c
  echo "$hash  $file" | sha512sum -c
done
if bash tool/prepare_gentoo.sh v0.3-beta "$tmp"; then exit 1; fi
tar -czf "$file" -C "$tmp/bundle" ./data
if bash tool/prepare_gentoo.sh v0.3 "$tmp"; then exit 1; fi
