#!/bin/bash
# build-dmg.sh - Compile ThermalGuard (Swift, x86_64), package a verified DMG.
#
# Runs on the GitHub Actions macOS runner. Verification levels are kept
# separate and each failure fails the build:
#   1. compile           - swiftc must build with no errors
#   2. self-test         - the compiled binary runs and reads core signals
#   3. packaging         - hdiutil create + mount + contents check
# Levels 1-3 do NOT prove on-device behavior (sleep/Continue/trigger) on the
# user's the target laptop; that verification happens on his machine, with the built-in
# "Simulate Overheating (Test)" flow first (never sleeps).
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

log() { printf '[build] %s\n' "$*"; }
fail() { printf '[build] FAIL: %s\n' "$*" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$APP/Contents/MacOS" "$STAGE" "$MOUNT"

# 0. Unit tests for temperature decoding (native arch of the runner).
log "running temperature unit tests"
swiftc "$SRC_DIR/Temperature.swift" "$REPO_ROOT/Tests/TemperatureTests/main.swift" \
  -o "$WORK/temperature-tests" || fail "test build failed"
"$WORK/temperature-tests" || fail "temperature unit tests failed"

# 1. Compile for the user's Intel Mac from the (arm64) runner.
log "compiling C sensor bridge and Swift source (x86_64)"
uname -m
sw_vers
xcrun clang -O2 -Wall -Wextra -target x86_64-apple-macosx13.0 \
  -c "$SRC_DIR/SensorBridge.c" -o "$WORK/SensorBridge.o" \
  || fail "clang failed"
swiftc -O -whole-module-optimization \
  -target x86_64-apple-macosx13.0 \
  -import-objc-header "$SRC_DIR/SensorBridge.h" \
  -framework AppKit -framework IOKit -framework Foundation \
  "$SRC_DIR/Temperature.swift" "$SRC_DIR/main.swift" "$WORK/SensorBridge.o" \
  -o "$APP/Contents/MacOS/ThermalGuard" \
  || fail "swiftc failed"

cp "$SRC_DIR/Info.plist" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null || fail "Info.plist invalid"
chmod +x "$APP/Contents/MacOS/ThermalGuard"

# Ad-hoc sign so Gatekeeper treats it consistently (no paid dev account).
log "ad-hoc codesign"
codesign --force --sign - "$APP" || fail "codesign failed"
codesign --verify --deep --strict "$APP" || fail "codesign verify failed"

# 2. Runtime self-test on the runner (native artifact, headless).
#    Pass criterion is completion (SELFTEST_DONE printed): the binary ran
#    and its sensor code paths executed on macOS. Exit code is NOT the
#    criterion - xcpm sysctls are Intel-only, so core signals may read as
#    unavailable on the arm64 runner; that is a host difference, and the
#    output below records exactly what was readable.
log "running self-test artifact"
set +e
"$APP/Contents/MacOS/ThermalGuard" --selftest > "$SELFTEST" 2>&1
ST_STATUS=$?
set -e
cat "$SELFTEST"
grep -q 'SELFTEST_DONE' "$SELFTEST" \
  || fail "self-test did not complete (exit $ST_STATUS)"

# Native UI smoke test: render actual AppKit alert views and exercise both
# simulated buttons. Never invoke cooldown or request system sleep here.
mkdir -p "$WORK/ui"
TG_UI_DIR="$WORK/ui" "$APP/Contents/MacOS/ThermalGuard" --ui-selftest > "$WORK/ui-test.txt" 2>&1 &
UI_PID=$!
(sleep 30; kill "$UI_PID" 2>/dev/null || true) &
WATCHDOG=$!
if wait "$UI_PID"; then UI_STATUS=0; else UI_STATUS=$?; fi
kill "$WATCHDOG" 2>/dev/null || true
wait "$WATCHDOG" 2>/dev/null || true
cat "$WORK/ui-test.txt"
[ "$UI_STATUS" -eq 0 ] || fail "UI test failed (exit $UI_STATUS)"
grep -q UI_SELFTEST_DONE_NO_SLEEP "$WORK/ui-test.txt" || fail "UI test incomplete"
[ -s "$WORK/ui/simulation-0.png" ] && [ -s "$WORK/ui/simulation-1.png" ] || fail "UI pixels missing"

# 3. Package and mount-verify the DMG.
log "creating $DMG_NAME"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"   # drag-to-install target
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
[ -L "$MOUNT/Applications" ] || fail "mounted Applications shortcut missing"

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
