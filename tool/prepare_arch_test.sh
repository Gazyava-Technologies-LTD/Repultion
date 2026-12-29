#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

file="$tmp/Repultion-linux-x64.tar.gz"
mkdir -p "$tmp/bundle"/{lib,data}
touch "$tmp/bundle"/{repultion,data/icudtl.dat,lib/lib{agy_core,cnativeapi,flutter_linux_gtk,app}.so}
chmod 700 "$tmp/bundle/lib" "$tmp/bundle/data"
chmod 600 "$tmp/bundle"/lib/*.so "$tmp/bundle/data/icudtl.dat"
tar -czf "$file" -C "$tmp/bundle" .

verify_pkg_metadata() {
  local pkg=$1
  local version=$2

  [[ -s "$pkg" ]]
  local info
  info=$(zstd -dc "$pkg" | tar -xOf - .PKGINFO)
  grep -Fxq "pkgname = repultion-bin" <<< "$info"
  grep -Fxq "pkgver = $version-1" <<< "$info"
  grep -Fxq "arch = x86_64" <<< "$info"
  local expected_license
  expected_license=$([[ $version == 0.3 ]] && echo AGPL-3.0-only || echo GPL-3.0-only)
  grep -Fxq "license = $expected_license" <<< "$info"

  local listing
  listing=$(zstd -dc "$pkg" | tar -tf -)
  for entry in .PKGINFO .MTREE opt/repultion/repultion usr/bin/repultion usr/share/applications/dev.gitveu.repultion.desktop usr/share/icons/hicolor/scalable/apps/dev.gitveu.repultion.svg; do
    grep -Fxq "$entry" <<< "$listing" || { echo "Missing $entry in $pkg" >&2; exit 1; }
  done

  # Verify numeric UID/GID (0/0) and normalized modes on every archive entry.
  local verbose
  verbose=$(zstd -dc "$pkg" | tar --numeric-owner -tvf -)
  awk '
    $2 != "0/0" {
      print "Non-root owner in archive: " $0 > "/dev/stderr"
      exit 1
    }
    $6 == "opt/repultion/" && $1 != "drwxr-xr-x" { print "Bad dir mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == "opt/repultion/lib/" && $1 != "drwxr-xr-x" { print "Bad lib dir mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == "opt/repultion/repultion" && $1 != "-rwxr-xr-x" { print "Bad bin mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == "opt/repultion/lib/libagy_core.so" && $1 != "-rw-r--r--" { print "Bad so mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == "opt/repultion/data/icudtl.dat" && $1 != "-rw-r--r--" { print "Bad data mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == ".PKGINFO" && $1 != "-rw-r--r--" { print "Bad .PKGINFO mode: " $0 > "/dev/stderr"; exit 1 }
    $6 == ".MTREE" && $1 != "-rw-r--r--" { print "Bad .MTREE mode: " $0 > "/dev/stderr"; exit 1 }
  ' <<< "$verbose"

  # Verify decompressed .MTREE has uid=0 gid=0 and normalized modes for all entries.
  local mtree
  mtree=$(zstd -dc "$pkg" | tar -xOf - .MTREE | gzip -dc)
  awk '
    function get_attr(line, key,    i, n, parts, kv) {
      n = split(line, parts, " ")
      for (i = 2; i <= n; i++) {
        if (index(parts[i], key "=") == 1) {
          return substr(parts[i], length(key) + 2)
        }
      }
      return ""
    }
    /^#mtree/ || /^$/ { next }
    /^\/set / {
      if ((v = get_attr($0, "uid")) != "") cur_uid = v
      if ((v = get_attr($0, "gid")) != "") cur_gid = v
      if ((v = get_attr($0, "mode")) != "") cur_mode = v
      next
    }
    {
      path = $1
      uid = get_attr($0, "uid"); if (uid == "") uid = cur_uid
      gid = get_attr($0, "gid"); if (gid == "") gid = cur_gid
      mode = get_attr($0, "mode"); if (mode == "") mode = cur_mode
      if (uid != "0" || gid != "0") {
        print "Non-root owner in .MTREE for " path ": uid=" uid " gid=" gid > "/dev/stderr"
        exit 1
      }
      if (mode == "700" || mode == "600") {
        print "Private umask mode leaked into .MTREE for " path ": mode=" mode > "/dev/stderr"
        exit 1
      }
      seen[path] = mode
    }
    END {
      if (seen["./opt/repultion"] != "755") { print "Bad .MTREE mode for ./opt/repultion: " seen["./opt/repultion"] > "/dev/stderr"; exit 1 }
      if (seen["./opt/repultion/repultion"] != "755") { print "Bad .MTREE mode for ./opt/repultion/repultion: " seen["./opt/repultion/repultion"] > "/dev/stderr"; exit 1 }
      if (seen["./opt/repultion/lib/libagy_core.so"] != "644") { print "Bad .MTREE mode for libagy_core.so: " seen["./opt/repultion/lib/libagy_core.so"] > "/dev/stderr"; exit 1 }
      if (seen["./opt/repultion/data/icudtl.dat"] != "644") { print "Bad .MTREE mode for icudtl.dat: " seen["./opt/repultion/data/icudtl.dat"] > "/dev/stderr"; exit 1 }
      if (seen["./.PKGINFO"] != "644") { print "Bad .MTREE mode for ./.PKGINFO: " seen["./.PKGINFO"] > "/dev/stderr"; exit 1 }
    }
  ' <<< "$mtree"
}

for mask in 022 077; do
  for version in 0.3 0.3.3; do
    out_dir="$tmp/out_${mask}_${version}"
    mkdir -p "$out_dir"
    cp "$file" "$out_dir/Repultion-linux-x64.tar.gz"
    (
      umask "$mask"
      bash tool/prepare_arch.sh "v$version" "$out_dir"
    )
    verify_pkg_metadata "$out_dir/repultion-bin-$version-1-x86_64.pkg.tar.zst" "$version"
  done
done

if bash tool/prepare_arch.sh v0.3-beta "$tmp"; then exit 1; fi
tar -czf "$file" -C "$tmp/bundle" ./data
if bash tool/prepare_arch.sh v0.3 "$tmp"; then exit 1; fi
echo "OK: prepare_arch_test.sh passed"
