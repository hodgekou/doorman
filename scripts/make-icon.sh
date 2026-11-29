#!/usr/bin/env bash
# 生成 Support/AppIcon-1024.png、Support/AppIcon.icns，并同步 README 和网站用的 docs/assets/icon*.png
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PNG="$ROOT/Support/AppIcon-1024.png"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift "$ROOT/scripts/make-icon.swift" "$PNG"

ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$PNG" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z "$d" "$d" "$PNG" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$ROOT/Support/AppIcon.icns"
cp "$PNG" "$ROOT/docs/assets/icon.png"
sips -z 256 256 "$PNG" --out "$ROOT/docs/assets/icon-256.png" >/dev/null
echo "已生成 $ROOT/Support/AppIcon.icns"
