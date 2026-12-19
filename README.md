# ThermalGuard 0.8

Native menu-bar guard for macOS 13 or later, Intel (x86_64). It watches the
SSD's own temperature and, at the limit you set, darkens the screen and shows a
"cooling down" panel until the drive cools.

## Why the temperature source changed

Earlier builds triggered on macOS thermal status. On this class of machine that
status never carried a usable temperature series, so a status-based trigger
could not fire. The only usable series is the SSD's NVMe SMART composite
temperature, read through IOKit with no privileges, no driver and no
administrator rights. That is the source this build uses.

## Use

Open the disk image and copy ThermalGuard to Applications. Launch it and look
for the menu-bar readout: it shows the current SSD temperature, for example
`72°`. The menu offers:

- **Trigger temperature**: 68, 70, 72, 75, 78 or 80 °C. Default 72 °C.
- **When the limit is reached**: `Dark screen + cooling window` (default) or
  `Sleep the whole Mac`.
- **Check Now**: read the SSD immediately.
- **Test cooling window (no sleep)**: preview the panel. Nothing sleeps and no
  password is asked.
- **Copy diagnostics**: current reading, settings and the last 40 log lines on
  the clipboard.
- **Start at login**: adds or removes a per-user LaunchAgent so the guard is
  running after a restart.
- **Quit ThermalGuard**: stops monitoring.

## What happens at the limit

The display is asked to sleep with `pmset displaysleepnow`. No password and no
administrator prompt is involved. A full-screen panel then appears on every
display showing the live temperature, a countdown of how long the panel has
been up, and one button: **Wake early (no password)**. The panel closes by
itself once the drive has cooled 4 °C below the trigger.

After any panel closes the guard pauses for 10 minutes and re-arms only when
the drive is back below the trigger minus 4 °C, so it cannot loop on the same
hot spell. Raise the trigger from the menu if it fires more often than you want.

If you switch the action to `Sleep the whole Mac`, the machine is asked to
sleep with `pmset sleepnow` and the panel is shown until it does. Waking is up
to you.

## Limits

- The NVMe SMART composite figure is the drive's own summary, not a guaranteed
  physical hotspot. It is the number the drive reports about itself.
- The panel is a window, not a lock: anything that dismisses it ends the
  cooldown. It never locks the screen or changes a password.
- If the SSD cannot be read the menu-bar readout shows `--°` and the guard does
  nothing. It never treats a missing reading as a cool one.
- Display sleep is a request. On hardware where the panel does not switch off,
  the black panel still covers the screen.
- Ad-hoc signed, not notarized: macOS may ask you to allow it once in
  System Settings > Privacy & Security. Do not disable Gatekeeper.

## Log

`~/laptop-monitor/data/thermalguard.log` records each start, trigger, cooling
panel close and any failed power request. It rotates at about 500 KB.

## Verification in CI

Each build compiles the Objective-C reader and the Swift app for x86_64, runs
the decode and service-selection fixtures, reads every signal and the SSD
temperature once on a real macOS host, renders the actual panel and the actual
notice (clicking both, never sleeping), then creates and mounts the disk image
and checks its contents. None of that proves behavior on your own laptop; the
temperature that matters is the one your drive reports there.

## Sources

NVMe SMART / health information log, composite temperature at bytes 1-2 in
Kelvin (NVM Express Base Specification, figure "SMART / Health Information Log").

Apple thermal state semantics:
https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/RespondToThermalStateChanges.html

Apple pmset manual:
https://github.com/apple-oss-distributions/PowerManagement/blob/main/pmset/pmset.1
