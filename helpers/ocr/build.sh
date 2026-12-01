#!/bin/sh
# Build bitfluent-ocr in release mode and copy it to <repo>/bin/.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
/usr/bin/swift build --package-path "$here" -c release
mkdir -p "$root/bin"
cp "$(/usr/bin/swift build --package-path "$here" -c release --show-bin-path)/bitfluent-ocr" "$root/bin/"
echo "built $root/bin/bitfluent-ocr"
