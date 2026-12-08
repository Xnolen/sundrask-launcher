#!/bin/sh
# Packs an exported build of the game for a release: a zip and its SHA-256.
#
#   ./pack_build.sh v0.4.2 linux   ~/Sundrask/export/linux
#   ./pack_build.sh v0.4.2 windows ~/Sundrask/export/windows
#
# Result: builds/sundrask-v0.4.2-linux.zip and builds/sundrask-v0.4.2-linux.zip.sha256
set -e

if [ $# -ne 3 ]; then
	echo "usage: $0 <tag> <linux|windows|macos> <folder with the exported game>"
	exit 1
fi
tag=$1
platform=$2
src=$3
name="sundrask-$tag-$platform.zip"
out="$(pwd)/builds"

mkdir -p "$out"
rm -f "$out/$name" "$out/$name.sha256"
(cd "$src" && zip -qr "$out/$name" .)
(cd "$out" && sha256sum "$name" > "$name.sha256")

echo "made builds/$name"
cat "$out/$name.sha256"
