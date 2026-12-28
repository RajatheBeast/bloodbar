#!/bin/sh
set -eu

VERSION="1.1"
BUNDLE_VERSION="1.1.0"
BLOOD_BIN="${BLOOD_BIN:-$HOME/.blood/bin/blood}"
if ! [ -x "$BLOOD_BIN" ]; then
  BLOOD_BIN="$(command -v blood)"
fi

MAKE_RELEASE=0
for arg in "$@"; do
  case "$arg" in
    --release) MAKE_RELEASE=1 ;;
  esac
done

"$BLOOD_BIN" test
"$BLOOD_BIN" check
"$BLOOD_BIN" lint
"$BLOOD_BIN" build telemetry.main --release --opt z --lto full -o ./telemetry
strip -x ./telemetry 2>/dev/null || true

if [ ! -f "./assets/AppIcon.icns" ]; then
  mkdir -p ./assets ./AppIcon.iconset
  swift scripts/make_icon.swift ./AppIcon.iconset
  python3 -c '
import struct, os, zlib

def recompress_png(png_bytes):
    sig = png_bytes[:8]
    pos = 8
    idat_parts = []
    before, after = [], []
    seen_idat = False
    while pos < len(png_bytes):
        length = struct.unpack(">I", png_bytes[pos:pos+4])[0]
        ctype = png_bytes[pos+4:pos+8]
        cdata = png_bytes[pos+8:pos+8+length]
        pos += 12 + length
        if ctype == b"IDAT":
            seen_idat = True
            idat_parts.append(cdata)
        elif ctype in (b"IHDR", b"IEND"):
            chunk = struct.pack(">I", len(cdata)) + ctype + cdata + struct.pack(">I", zlib.crc32(ctype + cdata) & 0xffffffff)
            (after if seen_idat else before).append(chunk)
    best = zlib.compress(zlib.decompress(b"".join(idat_parts)), 9)
    idat = struct.pack(">I", len(best)) + b"IDAT" + best + struct.pack(">I", zlib.crc32(b"IDAT" + best) & 0xffffffff)
    return sig + b"".join(before) + idat + b"".join(after)

entries = [
    (b"icp4", "icon_16x16.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"ic12", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic09", "icon_512x512.png"),
]
chunks = []
for tag, name in entries:
    data = recompress_png(open(os.path.join("AppIcon.iconset", name), "rb").read())
    chunks.append(tag + struct.pack(">I", len(data) + 8) + data)
body = b"".join(chunks)
open("assets/AppIcon.icns", "wb").write(b"icns" + struct.pack(">I", len(body) + 8) + body)
'
  rm -rf ./AppIcon.iconset
fi

APP_DIR="./Telemetry.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp ./telemetry "$APP_DIR/Contents/MacOS/Telemetry"
chmod +x "$APP_DIR/Contents/MacOS/Telemetry"
cp ./assets/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Telemetry</string>
    <key>CFBundleDisplayName</key>
    <string>Telemetry</string>
    <key>CFBundleIdentifier</key>
    <string>local.telemetry.app</string>
    <key>CFBundleVersion</key>
    <string>${BUNDLE_VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>Telemetry</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR v${VERSION} ($(du -h ./telemetry | awk '{print $1}') binary, $(du -sh "$APP_DIR" | awk '{print $1}') bundle)"

if [ "$MAKE_RELEASE" -eq 1 ]; then
  DIST_DIR="./dist"
  STAGE_DIR="$DIST_DIR/dmg_stage"
  ZIP_PATH="$DIST_DIR/Telemetry-${VERSION}-macos-arm64.zip"
  DMG_PATH="$DIST_DIR/Telemetry-${VERSION}-macos-arm64.dmg"
  PKG_PATH="$DIST_DIR/Telemetry-${VERSION}-macos-arm64.pkg"

  rm -rf "$DIST_DIR"
  mkdir -p "$STAGE_DIR"

  pkgbuild \
    --component "$APP_DIR" \
    --install-location /Applications \
    --identifier local.telemetry.app \
    --version "${BUNDLE_VERSION}" \
    "$PKG_PATH" >/dev/null

  ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

  cp -R "$APP_DIR" "$STAGE_DIR/Telemetry.app"
  ln -s /Applications "$STAGE_DIR/Applications"
  hdiutil create -volname "Telemetry ${VERSION}" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$STAGE_DIR"

  (cd "$DIST_DIR" && shasum -a 256 \
    "Telemetry-${VERSION}-macos-arm64.pkg" \
    "Telemetry-${VERSION}-macos-arm64.dmg" \
    "Telemetry-${VERSION}-macos-arm64.zip" > SHA256SUMS.txt)

  echo "Release artifacts:"
  ls -lh "$DIST_DIR"
fi
