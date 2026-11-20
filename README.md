# ThermalGuard

Private. Native macOS menu-bar app for the target Intel laptop (macOS 13+, x86_64).

Watches the laptop's thermal state once a minute (and on every macOS thermal-state change). On overheating it shows a dialog: **Sleep 10 Minutes** (schedules a one-shot wake and sleeps, one admin prompt) or **Continue** (snoozes warnings 10 minutes). A **Simulate Overheating (Test)** menu item previews the exact dialog and buttons with a clear TEST marker - nothing sleeps, no wake is scheduled, no password is asked.

## Detection

The only trigger is macOS's documented thermal state (`ProcessInfo.thermalState`) reaching **serious** or **critical** - the system's own assessment, pending the user's approval of exactly this. Reliability on this specific laptop is unverified (a unsupported hardware exposes no temperature sensors, so whether the state leaves nominal under heat is unknown until real use); the app makes no protection claim beyond what testing shows, and a nominal reading alone never triggers anything.

## Signals (diagnostic display only - never triggers)

- `machdep.xcpm.cpu_thermal_level` - XCPM thermal index. Not a temperature; undocumented scale, can exceed 100. Not established overheating detection.
- `CPU_Speed_Limit` - 100 means no limiting; below 100 macOS is throttling (heat or power - multi-cause).
- Battery `Temperature` raw value - units unverified on this machine (tenths of Kelvin vs centi-degrees); shown in `--selftest` only, never converted to degrees.
- No CPU temperature reading was returned by any check (root powermetrics captured an empty SMC sensors section, 2026-11-20).

## Privilege model

Everything is unprivileged and read-only except one action: `pmset schedule wakeorpoweron` behind a single admin prompt when the user picks Sleep. The app never cancels existing scheduled events. Sleep itself goes through System Events (no privileges).

## Build

`bash scripts/build-dmg.sh` on any Mac (or the GitHub Actions `build-dmg` workflow, manual trigger). Compiles for x86_64, ad-hoc signs, runs a headless `--selftest`, creates the DMG, mounts it and checks contents. CI verification proves compile + runtime-on-runner + packaging; on-device behavior is verified on the the target laptop itself.

## Status

Sensor layer finalized pending the user's approval of the thermal-state trigger. Not yet pushed or built.
