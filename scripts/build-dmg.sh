#!/bin/bash
# build-dmg.sh - Compile ThermalGuard (Swift + one Objective-C reader, x86_64),
# package a verified DMG.
#
# Runs on the GitHub Actions macOS runner. Verification levels stay separate
# and each failure fails the build:
#   1. compile       - clang and swiftc must both build with no errors
#   2. self-test     - the compiled binary reads every signal and the SSD
#                      temperature path, and prints its decode fixtures
#   3. UI test       - renders the cooling panel and the notice, no sleep
#   4. packaging     - hdiutil create + mount + contents check
# Levels 1-4 do NOT prove on-device behavior on the target laptop; the
# temperature that matters is read from the SSD's own SMART data there.
set -euo pipefail

VERSION="0.8"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_DIR="$REPO_ROOT/Sources/ThermalGuard"
WORK="${RUNNER_TEMP:-/tmp}/thermalguard-build"
APP="$WORK/ThermalGuard.app"
STAGE="$WORK/stage"
MOUNT="$WORK/mnt"
DMG_NAME="ThermalGuard-${VERSION}.dmg"
OUT="$WORK/$DMG_NAME"
SELFTEST="$WORK/selftest.txt"
OBJ="$WORK/NVMeSmart.o"

log() { printf '[build] %s\n' "$*"; }
fail() { printf '[build] FAIL: %s\n' "$*" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$APP/Contents/MacOS" "$STAGE" "$MOUNT"

log "compiling the NVMe SMART reader (Objective-C, x86_64)"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
xcrun --sdk macosx clang -c -fobjc-arc -O2 \
  -target x86_64-apple-macosx13.0 \
  -isysroot "$SDK_PATH" \
  -o "$OBJ" "$SRC_DIR/NVMeSmart.m" \
  || fail "clang failed"

log "compiling the Swift app (x86_64) and linking the reader"
uname -m
sw_vers
swiftc -O -whole-module-optimization \
  -target x86_64-apple-macosx13.0 \
  -import-objc-header "$SRC_DIR/ThermalGuard-Bridging-Header.h" \
  -Xcc -I"$SRC_DIR" \
  -framework AppKit -framework IOKit -framework Foundation \
  "$SRC_DIR/main.swift" "$OBJ" \
  -o "$APP/Contents/MacOS/ThermalGuard" \
  || fail "swiftc failed"

cp "$SRC_DIR/Info.plist" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null || fail "Info.plist invalid"
chmod +x "$APP/Contents/MacOS/ThermalGuard"

log "ad-hoc codesign"
codesign --force --sign - "$APP" || fail "codesign failed"
codesign --verify --deep --strict "$APP" || fail "codesign verify failed"

# 2. Runtime self-test. The pass criterion is completion (SELFTEST_DONE): the
#    binary ran and every sensor path executed on real macOS. On an Apple
#    Silicon runner the Intel-only diagnostics read as unavailable; the SSD
#    temperature line records exactly what the NVMe SMART path returned there.
log "running self-test artifact"
set +e
"$APP/Contents/MacOS/ThermalGuard" --selftest > "$SELFTEST" 2>&1
ST_STATUS=$?
set -e
cat "$SELFTEST"
grep -q 'SELFTEST_DONE' "$SELFTEST" \
  || fail "self-test did not complete (exit $ST_STATUS)"
grep -q 'smart_decode_selftest=PASS' "$SELFTEST" \
  || fail "SMART decode/selection fixtures failed"

# 3. Native UI smoke test: render the real cooling panel and the real notice,
#    click through both, never request display or system sleep.
mkdir -p "$WORK/ui"
TG_UI_DIR="$WORK/ui" "$APP/Contents/MacOS/ThermalGuard" --ui-selftest > "$WORK/ui-test.txt" 2>&1 &
UI_PID=$!
(sleep 40; kill "$UI_PID" 2>/dev/null || true) &
WATCHDOG=$!
if wait "$UI_PID"; then UI_STATUS=0; else UI_STATUS=$?; fi
kill "$WATCHDOG" 2>/dev/null || true
wait "$WATCHDOG" 2>/dev/null || true
cat "$WORK/ui-test.txt"
[ "$UI_STATUS" -eq 0 ] || fail "UI test failed (exit $UI_STATUS)"
grep -q UI_SELFTEST_DONE_NO_SLEEP "$WORK/ui-test.txt" || fail "UI test incomplete"
[ -s "$WORK/ui/simulation-0.png" ] && [ -s "$WORK/ui/simulation-1.png" ] || fail "UI pixels missing"

# 4. Package and mount-verify the DMG.
log "creating $DMG_NAME"
cp -R "$APP" "$STAGE/"
cp "$REPO_ROOT/README.md" "$STAGE/README.txt"
hdiutil create -volname "ThermalGuard" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null \
  || fail "hdiutil create failed"
[ -s "$OUT" ] || fail "DMG missing after create"

log "mounting DMG for verification"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$OUT" >/dev/null \
  || fail "DMG did not mount"
trap 'hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true' EXIT

[ -x "$MOUNT/ThermalGuard.app/Contents/MacOS/ThermalGuard" ] \
  || fail "mounted app launcher missing/not executable"
[ -f "$MOUNT/ThermalGuard.app/Contents/Info.plist" ] || fail "mounted Info.plist missing"
plutil -lint "$MOUNT/ThermalGuard.app/Contents/Info.plist" >/dev/null \
  || fail "mounted Info.plist invalid"
[ -f "$MOUNT/README.txt" ] || fail "mounted README missing"

hdiutil detach "$MOUNT" >/dev/null || fail "detach failed"
trap - EXIT

HASH="$(shasum -a 256 "$OUT" | awk '{print $1}')"
SIZE="$(stat -f%z "$OUT")"
log "OK: $DMG_NAME ($SIZE bytes)"
log "sha256: $HASH"

{
  echo "version=$VERSION"
  echo "dmg_path=$OUT"
  echo "dmg_name=$DMG_NAME"
  echo "dmg_sha256=$HASH"
  echo "selftest_path=$SELFTEST"
} >> "$GITHUB_OUTPUT"

echo "ui_path=$WORK/ui" >> "$GITHUB_OUTPUT"
echo "ui_log=$WORK/ui-test.txt" >> "$GITHUB_OUTPUT"
