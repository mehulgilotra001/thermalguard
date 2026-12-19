# ThermalGuard test build

Native menu-bar app for macOS 13 or later, Intel. Shows measured temperatures (SSD, and CPU where the Mac publishes it) next to macOS system thermal status.

## Use

Open the disk image and drag ThermalGuard onto the Applications shortcut. Open it once from Applications: it adds itself as a login item (System Settings > General > Login Items) and from then on starts in the background at every login, in the menu bar only, with no Dock icon. "Start at Login" in its menu turns that off, and it stays off. No EFI change, driver or root helper is installed. Quit stops monitoring until the next login.

The disk image is ad-hoc signed, not notarized: the first time, open it with right-click > Open, or allow it in System Settings > Privacy & Security.

Choose "Simulate Overheating (Test)" to preview the warning. Both buttons in that clearly marked simulation are harmless: no password, wake scheduling or actual sleep.

In real use the cooldown is offered when the SSD stays above 72 °C for two readings in a row (about two minutes), or when macOS reports serious or critical thermal status. "Sleep 10 Minutes" asks for administrator authorization, adds a one-shot wake about ten minutes later, then requests sleep. "Continue" postpones warnings for ten minutes; it does not cool the device. Save your work before sleeping. Existing scheduled events are not cancelled or changed.

The wake time is a request, not a guarantee. Earlier scheduled wakes, lid position, power and firmware may change the result. Actual sleep/wake on this the target laptop has not been tested. A failed sleep request can leave the added wake scheduled; failures are reported rather than called success.

## Important limitation

Apple says unsupported or unknown thermal awareness always reports nominal. This app cannot distinguish that from a genuinely nominal condition. Reliability on this unsupported hardware is unverified. A nominal display is not proof the laptop is cool, and this test build is not a safety device. The SMC on the target laptop has no CPU temperature keys; the SSD sensor is the measured temperature available there. No stress test is needed or performed.

## Temperatures

The menu bar shows, for example, `SSD 78° 37%` (SSD temperature, then CPU usage), and the menu lists each source:

- **SSD**: the NVMe drive's own composite temperature from SMART health data. Readable without administrator rights. It is the drive's sensor, not the CPU's.
- **CPU**: read from the SMC (keys TC0P, TC0D, TC0E, ...). On the target laptop the SMC publishes no CPU temperature at all: VirtualSMC is loaded without its SMCProcessor plugin, so the CPU shows "n/a". Nothing is estimated in its place. Adding SMCProcessor to the OpenCore EFI would make it appear; this app does not change the EFI.
- **Battery**: the registry value read 2931 in every sample over 15 days, charging or not, so it is a fixed driver value, not a sensor. It stays raw in `--selftest` only.

Temperatures are read in the background once a minute and hidden if a reading is more than three minutes old. The SSD reading drives the 72 °C cooldown; the CPU temperature, when present, is displayed only. The menu bar also shows overall CPU usage, e.g. `SSD 78° 37%`, and the menu lists the macOS status, CPU speed limit and XCPM level.

Other displayed values (L = undocumented thermal index, % = CPU speed limit) are diagnostic only, not temperature and never triggers.

## Verification

The native build checks compilation, ad-hoc signature, read-only diagnostics, both harmless simulated alert buttons, actual AppKit alert rendering, and mounting the resulting disk image. None proves real sensor reliability or physical sleep/wake on this the target laptop. Ad-hoc signing is not Apple notarization; macOS may block an unnotarized downloaded app. Do not disable Gatekeeper system-wide.

## Sources

Apple thermal awareness semantics, including unsupported nominal behavior:
https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/RespondToThermalStateChanges.html

Apple pmset manual:
https://github.com/apple-oss-distributions/PowerManagement/blob/main/pmset/pmset.1
