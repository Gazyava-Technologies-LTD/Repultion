#!/usr/bin/env bash
# Build the Portage zipfile repository from the just-built Linux artifact.
set -euo pipefail

tag=${1:?expected a release tag}
dist=${2:?expected the release directory}
[[ $tag =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || { echo "Invalid tag: $tag" >&2; exit 1; }
version=${tag#v}
root=$(cd "$(dirname "$0")/.." && pwd)
name=Repultion-linux-x64.tar.gz
archive="$dist/$name"
dest="$dist/repultion-gentoo.zip"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Check the bundle layout before calculating Portage's distfile hashes.
tar -tzf "$archive" > "$work/contents"
for path in repultion data/icudtl.dat lib/libagy_core.so lib/libcnativeapi.so lib/libflutter_linux_gtk.so lib/libapp.so; do
  grep -Fxq "./$path" "$work/contents" || { echo "Missing $path" >&2; exit 1; }
done

cp -R "$root/tool/gentoo" "$work/repultion"
package="$work/repultion/dev-util/repultion-bin"
base=("$package"/repultion-bin-*.ebuild)
[[ ${#base[@]} == 1 && -f ${base[0]} ]] || { echo "Expected one base ebuild" >&2; exit 1; }
ebuild="$package/repultion-bin-$version.ebuild"
if [[ ${base[0]} != "$ebuild" ]]; then
  mv "${base[0]}" "$ebuild"
  sed -i 's/^LICENSE="AGPL-3 /LICENSE="GPL-3 /' "$ebuild"
fi
bash -n "$ebuild"
blake=$(b2sum < "$archive")
sha=$(sha512sum < "$archive")
printf 'DIST repultion-bin-%s-linux-x64.tar.gz %s BLAKE2B %s SHA512 %s\n' \
  "$version" "$(stat -c %s "$archive")" "${blake%% *}" "${sha%% *}" > "$package/Manifest"

# Include explicit directory entries for Portage's zipfile sync backend.
(cd "$work" && zip -qr overlay.zip repultion)
mv "$work/overlay.zip" "$dest"
