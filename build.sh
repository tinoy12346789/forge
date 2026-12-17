#!/bin/sh
# Builds Forge.app with swiftc. Apple Silicon, macOS 14 or later, no Xcode project.
#
#   ./build.sh            build build/Forge.app
#   ./build.sh test       build it, then run the self-test
#   ./build.sh run        build it, then open it
#
# The app is one executable. The same file is started again with --worker to run programs in their own process.
set -e
cd "$(dirname "$0")"

APP=build/Forge.app
BIN="$APP/Contents/MacOS/Forge"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp App/Info.plist "$APP/Contents/Info.plist"

echo "Compiling..."
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
    -framework AppKit -framework Metal -framework QuartzCore \
    -o "$BIN" Sources/main.swift Sources/*/*.swift

# Programs are compiled to machine code at run time, which needs the JIT entitlement. (The linker already signs
# the binary ad hoc, which is enough to run it here; this adds the entitlement for a hardened build.)
if ! codesign --force --sign - --entitlements App/Forge.entitlements "$APP" >/dev/null 2>&1; then
    echo "Note: could not sign $APP; it is still the linker's ad hoc signature, which runs on this Mac."
fi
echo "Built $APP"

case "$1" in
    test) "$BIN" --selftest ;;
    run) open "$APP" ;;
esac
