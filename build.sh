#!/bin/bash
# Builds rd-server (this Mac) and RemoteDesk.app (universal: Intel Macs included).
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH" CC=/usr/bin/clang CXX=/usr/bin/clang++
unset LDFLAGS CFLAGS
cargo build --release --target aarch64-apple-darwin
cargo build --release --target x86_64-apple-darwin --bin rd-client

app=RemoteDesk.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
lipo -create target/aarch64-apple-darwin/release/rd-client target/x86_64-apple-darwin/release/rd-client \
    -output "$app/Contents/MacOS/RemoteDesk"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Remote Desk</string>
  <key>CFBundleIdentifier</key><string>local.remote-desk.client</string>
  <key>CFBundleExecutable</key><string>RemoteDesk</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign -s - --force "$app"
cp target/aarch64-apple-darwin/release/rd-server rd-server
codesign -s - --force -i local.remote-desk.server rd-server
echo "Built rd-server and $app"
