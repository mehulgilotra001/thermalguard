# ThermalGuard test build

Native menu-bar app for macOS 13 or later, Intel. Uses macOS system thermal status, not measured CPU temperature.

## Use

Open the disk image and copy ThermalGuard to Applications. Launch it, then use its menu-bar item. No background service, login item, EFI change or added driver is installed. Quit stops monitoring.

Choose "Simulate Overheating (Test)" to preview the warning. Both buttons in that clearly marked simulation are harmless: no password, wake scheduling or actual sleep.

In real use the only trigger is macOS reporting serious or critical thermal status. "Sleep 10 Minutes" asks for administrator authorization, adds a one-shot wake about ten minutes later, then requests sleep. "Continue" postpones warnings for ten minutes; it does not cool the device. Save your work before sleeping. Existing scheduled events are not cancelled or changed.

The wake time is a request, not a guarantee. Earlier scheduled wakes, lid position, power and firmware may change the result. Actual sleep/wake on this the target laptop has not been tested. A failed sleep request can leave the added wake scheduled; failures are reported rather than called success.

## Important limitation

Apple says unsupported or unknown thermal awareness always reports nominal. This app cannot distinguish that from a genuinely nominal condition. Reliability on this unsupported hardware is unverified. A nominal display is not proof the laptop is cool, and this test build is not a safety device. Existing checks returned no CPU temperature reading. No stress test is needed or performed.

Other displayed values (L = undocumented thermal index, % = CPU speed limit) are diagnostic only, not temperature and never triggers. Battery raw data is not converted or displayed as degrees.

## Verification

The native build checks compilation, ad-hoc signature, read-only diagnostics, both harmless simulated alert buttons, actual AppKit alert rendering, and mounting the resulting disk image. None proves real sensor reliability or physical sleep/wake on this the target laptop. Ad-hoc signing is not Apple notarization; macOS may block an unnotarized downloaded app. Do not disable Gatekeeper system-wide.

## Sources

Apple thermal awareness semantics, including unsupported nominal behavior:
https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/RespondToThermalStateChanges.html

Apple pmset manual:
https://github.com/apple-oss-distributions/PowerManagement/blob/main/pmset/pmset.1
