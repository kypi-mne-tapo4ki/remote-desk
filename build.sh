#!/bin/bash
# Builds rd-server (this Mac) and RemoteDesk.app (universal: Intel Macs included).
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH" CC=/usr/bin/clang CXX=/usr/bin/clang++
unset LDFLAGS CFLAGS
cargo build --release --target aarch64-apple-darwin
cargo build --release --target x86_64-apple-darwin --bin rd-client

# A certificate of our own keeps macOS's permissions across rebuilds: they follow the certificate,
# where an ad-hoc signature changes with every build. tools/make-cert.sh makes one.
sign=-
security find-identity -p codesigning 2>/dev/null | grep -q '"Remote Desk"' && sign="Remote Desk"

app=RemoteDesk.app
build=$(date +%s)   # the client's version: rd-server hands a newer one to older clients
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create target/aarch64-apple-darwin/release/rd-client target/x86_64-apple-darwin/release/rd-client \
    -output "$app/Contents/MacOS/RemoteDesk"
# The icon: drawn by tools/icon.swift, in every size macOS asks for.
icons=target/icon.iconset
if [ ! -f target/AppIcon.icns ] || [ tools/icon.swift -nt target/AppIcon.icns ]; then
    rm -rf "$icons" && mkdir -p "$icons"
    swift tools/icon.swift target/icon-1024.png
    for n in 16 32 128 256 512; do
        sips -z $n $n target/icon-1024.png --out "$icons/icon_${n}x${n}.png" >/dev/null
        sips -z $((n * 2)) $((n * 2)) target/icon-1024.png --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
    done
    iconutil -c icns "$icons" -o target/AppIcon.icns
fi
cp target/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Remote Desk</string>
  <key>CFBundleIdentifier</key><string>local.remote-desk.client</string>
  <key>CFBundleExecutable</key><string>RemoteDesk</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign -s "$sign" --force --timestamp=none -i local.remote-desk.client "$app"
# Only when it changed: a new rd-server is a new app to macOS, without Screen Recording and
# Accessibility, and the running one would come back without them.
new=target/aarch64-apple-darwin/release/rd-server
codesign -s "$sign" --force --timestamp=none -i local.remote-desk.server "$new"
if ! cmp -s "$new" rd-server; then
    rm -f rd-server && cp "$new" rd-server
    [ "$sign" = - ] && echo "rd-server changed: allow it Screen Recording and Accessibility again"
fi
# What rd-server sends to clients older than this build (read at every connection).
mkdir -p dist
rm -f dist/RemoteDesk.zip
ditto -c -k --keepParent "$app" dist/RemoteDesk.zip
echo "$build" > dist/version
echo "Built rd-server and $app ($build)"
