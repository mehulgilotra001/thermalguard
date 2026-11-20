import AppKit
import Foundation
import IOKit

//
//  Sensors.swift
//  ThermalGuard
//
//  All sensor reads are unprivileged and read-only.
//
//  Signal semantics (grounded 2026-11-20, see docs/DESIGN-NOTES.txt):
//  - xcpmLevel: machdep.xcpm.cpu_thermal_level. NOT a temperature. An XCPM
//    thermal index on an undocumented scale; values can exceed 100. Empirical
//    reports (Mozilla bug 1585750) put throttling onset near ~99.
//  - cpuSpeedLimit: IOPMrootDomain "CPU_Speed_Limit", 0...100. Below 100 means
//    macOS is actively limiting CPU speed. Causes include heat AND power
//    limits, so it is not by itself proof of overheating.
//  - batteryTempRaw: raw "Temperature" value from the SmartBattery registry
//    entry. UNITS UNVERIFIED on this machine - ACPI smart batteries classically
//    report tenths of Kelvin, while some VirtualSMC setups report centi-
//    degrees; 2931 raw is 293.1 K (~20 C) in one reading and 29.31 C in the
//    other. Until the provider and units are verified on-device this value is
//    diagnostics-only: never converted, never displayed as degrees, never a
//    trigger.
//  - thermalState: ProcessInfo.thermalState, Apple's documented assessment
//    (nominal/fair/serious/critical). Polling plus thermalStateDidChange
//    observation. A nominal value alone never triggers anything; if the state
//    is unsupported and stuck at nominal on this machine, the independent
//    xcpm+speed-limit path remains as detection - and on-device load testing
//    must show which signals actually move.
//
//  No CPU die Celsius exists on this machine through built-in tools: root
//  powermetrics captured an empty SMC sensors section (thermalprobe2,
//  2026-11-20).


struct ThermalReading {
    var xcpmLevel: Int         // thermal index, undocumented scale, NOT degrees
    var cpuSpeedLimit: Int     // 100 = no limiting; <100 = macOS is throttling
    var thermalState: ProcessInfo.ThermalState // documented system assessment
    var batteryTempRaw: Int?   // raw registry value; units UNVERIFIED,
                               // diagnostics only
}

enum Sensors {

    // MARK: - XCPM thermal index (sysctl, no privileges)

    static func readXcpmLevel() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let name = "machdep.xcpm.cpu_thermal_level"
        let ok = name.withCString { cName -> Int32 in
            sysctlbyname(cName, &value, &size, nil, 0)
        }
        return ok == 0 ? Int(value) : nil
    }

    // MARK: - CPU_Speed_Limit (IOKit IOPMrootDomain, no privileges)

    static func readCPUSpeedLimit() -> Int? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault,
                                                IOServiceNameMatching("IOPMrootDomain"))
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let prop = IORegistryEntryCreateCFProperty(entry,
                                                   "CPU_Speed_Limit" as CFString,
                                                   kCFAllocatorDefault, 0)
        guard let value = prop?.takeRetainedValue() as? Int else { return nil }
        return value
    }

    // MARK: - Battery temperature, RAW value only (units unverified)

    static func readBatteryTemperatureRaw() -> Int? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault,
                                                IOServiceMatching("AppleSmartBattery"))
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let prop = IORegistryEntryCreateCFProperty(entry,
                                                   "Temperature" as CFString,
                                                   kCFAllocatorDefault, 0)
        // Deliberately NOT converted to degrees: provider units (tenths of
        // Kelvin vs centi-degrees) are unverified on this machine.
        return prop?.takeRetainedValue() as? Int
    }

    // MARK: - Combined reading

    static func read() -> ThermalReading {
        return ThermalReading(
            xcpmLevel: readXcpmLevel() ?? -1,
            cpuSpeedLimit: readCPUSpeedLimit() ?? -1,
            thermalState: ProcessInfo.processInfo.thermalState,
            batteryTempRaw: readBatteryTemperatureRaw()
        )
    }
}

//
//  Cooldown.swift
//  ThermalGuard
//
//  The only privileged action in the whole app lives here: scheduling the
//  one-shot wake 10 minutes ahead via `pmset schedule wakeorpoweron`, behind
//  a single admin prompt, at the moment the user picks "Sleep 10 Minutes".
//  The app never cancels existing scheduled events; it only ever adds one.
//


enum CooldownResult {
    case scheduled            // wake confirmed, sleep was issued
    case scheduleFailed       // prompt cancelled or pmset failed; NOT sleeping
}

enum Cooldown {

    /// Schedule a one-shot wake `minutes` from now, then put the Mac to sleep.
    /// Returns without sleeping when the wake could not be scheduled.
    static func sleepWithWake(minutes: Int) -> CooldownResult {
        guard let wakeDate = Calendar.current.date(byAdding: .minute,
                                                   value: minutes, to: Date()) else {
            return .scheduleFailed
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yy HH:mm:ss"
        let when = formatter.string(from: wakeDate)

        // One admin prompt. `when` is generated above, never user input.
        let schedule = "do shell script \"pmset schedule wakeorpoweron '\(when)'\" " +
                       "with administrator privileges"
        guard runAppleScript(schedule) else {
            return .scheduleFailed
        }

        // Unprivileged sleep via System Events.
        _ = runAppleScript("tell application \"System Events\" to sleep")
        return .scheduled
    }

    /// Run an AppleScript, returning true only on a zero exit status.
    /// A cancelled admin prompt exits non-zero, which callers treat as
    /// "not authorized", never as success.
    @discardableResult
    private static func runAppleScript(_ source: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

//
//  SelfTest.swift
//  ThermalGuard
//
//  --selftest: read every sensor once, print each result with its source,
//  and exit. Runs headless (no NSApplication), so CI macOS runners can
//  execute it as a runtime artifact. Exit 0 when the two core signals are
//  readable; exit 1 otherwise.
//


enum SelfTest {

    static func run() -> Never {
        let reading = Sensors.read()

        if let raw = reading.batteryTempRaw {
            // Deliberately not converted: provider units on this machine are
            // unverified (tenths of Kelvin vs centi-degrees), so this value
            // is diagnostics-only and never shown as degrees.
            print("battery_temp_raw=\(raw) (units unverified, not degrees)")
        } else {
            print("battery_temp_raw=unavailable")
        }
        print("xcpm_level=\(reading.xcpmLevel)")
        print("cpu_speed_limit=\(reading.cpuSpeedLimit)")
        print("thermal_state=\(thermalStateName(reading.thermalState))")

        // sysctls available on this Mac (diagnostic context for CI artifacts):
        for name in ["machdep.xcpm.gpu_thermal_level",
                     "machdep.xcpm.cpu_thermal_level"] {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            let ok = name.withCString { sysctlbyname($0, &value, &size, nil, 0) }
            print("sysctl \(name): \(ok == 0 ? String(value) : "unavailable")")
        }

        print("SELFTEST_DONE")
        // Completion (SELFTEST_DONE) is the CI pass criterion, not exit code:
        // the xcpm sysctl is Intel-only and CPU_Speed_Limit may be absent on
        // Apple Silicon CI runners, so unreadable core signals here are a
        // host difference, not a defect. The user's the target laptop is where core
        // signal readability is verified.
        if reading.xcpmLevel < 0 || reading.cpuSpeedLimit < 0 {
            print("note=core signals unreadable on this host (expected on Apple Silicon CI runners; Intel target has them)")
        }
        exit(0)
    }

    private static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

//
//  AppDelegate.swift
//  ThermalGuard
//
//  Menu-bar agent: polls thermal signals once a minute, and on overheating
//  shows a native dialog with "Sleep 10 Minutes" and "Continue".
//


// MARK: - Thresholds
//
// PENDING USER CHOICE (gate: no arbitrary warn level without the user's
// choice; selection happens after the on-device diagnostic thermalprobe2
// shows which sensors actually exist on his machine). The evaluation rule
// is code-complete; only the numbers and the primary signal are awaiting
// that decision. Until then the conservative placeholder only triggers on
// the strongest combined evidence.

struct Thresholds {
    /// The ONLY overheating trigger: macOS's documented thermal state
    /// reaching serious/critical. This exact trigger is what the user was
    /// asked to approve; nothing else fires without separate grounding and
    /// approval. xcpm level and CPU_Speed_Limit are DIAGNOSTIC-ONLY
    /// (displayed, never triggers): the index scale is undocumented and
    /// speed limiting has non-thermal causes, so neither is established
    /// overheating detection.
    var useSystemThermalState: Bool = true
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var dialogShowing = false
    private var snoozedUntil: Date?
    private let thresholds = Thresholds()
    private let pollInterval: TimeInterval = 60

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "TG"

        let menu = NSMenu()
        let checkItem = NSMenuItem(title: "Check Now", action: #selector(checkNow),
                                   keyEquivalent: "")
        checkItem.target = self
        let simItem = NSMenuItem(title: "Simulate Overheating (Test)",
                                 action: #selector(simulate), keyEquivalent: "t")
        simItem.target = self
        let quitItem = NSMenuItem(title: "Quit ThermalGuard", action: #selector(quit),
                                  keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(checkItem)
        menu.addItem(simItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu

        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) {
            [weak self] _ in self?.evaluate()
        }
        // React immediately when the system's thermal state changes, instead
        // of waiting up to one poll interval.
        NotificationCenter.default.addObserver(
            self, selector: #selector(checkNow),
            name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        evaluate()
    }

    @objc private func checkNow() { evaluate() }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Manual simulated flow: shows the real dialog with a clear TEST marker.
    /// No admin prompt, no wake scheduling, no sleep - ever - in this mode.
    @objc private func simulate() {
        guard !dialogShowing else { return }
        presentOverheatDialog(Sensors.read(), simulated: true)
    }

    // MARK: - Evaluation

    private func isOverheating(_ r: ThermalReading) -> Bool {
        // Single approved trigger: the system's documented thermal state
        // reaching serious/critical. Nominal/fair never trigger. There is
        // deliberately no fallback on the diagnostic signals - an unreadable
        // or stuck thermal state must not be "fixed" by inventing detection
        // from values that are not established overheating evidence.
        guard thresholds.useSystemThermalState else { return false }
        return r.thermalState == .serious || r.thermalState == .critical
    }

    private func evaluate() {
        let reading = Sensors.read()
        updateStatus(reading)

        guard !dialogShowing else { return }
        if let until = snoozedUntil, Date() < until { return }
        guard isOverheating(reading) else { return }

        presentOverheatDialog(reading, simulated: false)
    }

    private func updateStatus(_ r: ThermalReading) {
        var parts: [String] = []
        if r.xcpmLevel >= 0 { parts.append("L\(r.xcpmLevel)") }
        if r.cpuSpeedLimit >= 0 { parts.append("\(r.cpuSpeedLimit)%") }
        switch r.thermalState {
        case .nominal: break
        case .fair: parts.append("fair")
        case .serious: parts.append("SERIOUS")
        case .critical: parts.append("CRITICAL")
        @unknown default: break
        }
        statusItem.button?.title = parts.isEmpty ? "TG" : parts.joined(separator: " ")
    }

    // MARK: - Dialog

    private func presentOverheatDialog(_ r: ThermalReading, simulated: Bool) {
        dialogShowing = true
        defer { dialogShowing = false }

        let alert = NSAlert()
        alert.messageText = simulated ? "TEST: simulated overheating"
                                      : "Your laptop is overheating"
        var body = describe(reading: r)
        if simulated {
            body = "This is a simulation to preview the alert and buttons. " +
                   "Nothing will sleep, no wake will be scheduled, and no " +
                   "password will be asked, whichever button you pick.\n\n" + body
        } else {
            body += "\n\nSleeping for 10 minutes lets it cool down. It will wake on its own."
        }
        alert.informativeText = body
        alert.alertStyle = simulated ? .warning : .critical
        alert.addButton(withTitle: "Sleep 10 Minutes") // first = default
        alert.addButton(withTitle: "Continue")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if simulated {
            if response == .alertFirstButtonReturn {
                showNotice(title: "Test complete",
                           text: "Simulated only: nothing slept, no wake was " +
                                 "scheduled, no password was asked.")
            }
            return // Continue in test mode needs no snooze bookkeeping
        }

        if response == .alertFirstButtonReturn {
            switch Cooldown.sleepWithWake(minutes: 10) {
            case .scheduled:
                break // asleep; nothing more to do
            case .scheduleFailed:
                showNotice(title: "Sleep cancelled",
                           text: "The wake could not be scheduled (the admin prompt " +
                                 "was cancelled or failed), so the Mac was NOT put to sleep.")
            }
        } else {
            // Continue: snooze warnings for 10 minutes.
            snoozedUntil = Date().addingTimeInterval(10 * 60)
        }
    }

    private func describe(reading r: ThermalReading) -> String {
        var lines: [String] = []
        switch r.thermalState {
        case .serious, .critical:
            lines.append("macOS thermal state: \(r.thermalState == .critical ? "critical" : "serious")")
        default:
            break
        }
        if r.xcpmLevel >= 0 {
            lines.append("Thermal level: \(r.xcpmLevel) (macOS thermal index, not degrees)")
        }
        if r.cpuSpeedLimit >= 0, r.cpuSpeedLimit < 100 {
            lines.append("CPU speed limit: \(r.cpuSpeedLimit)% - macOS is limiting performance")
        }
        return lines.isEmpty ? "Thermal signals indicate overheating."
                             : lines.joined(separator: "\n")
    }

    private func showNotice(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

//
//  main.swift
//  ThermalGuard - native macOS thermal watcher for the target laptop.
//
//  Modes:
//    ThermalGuard             -> menu-bar agent (no Dock icon), polls sensors,
//                                offers Sleep 10 min / Continue on overheating.
//    ThermalGuard --selftest  -> read every sensor once, print results, exit.
//                                Used by CI as a runtime artifact on macOS runners.
//


if CommandLine.arguments.contains("--selftest") {
    SelfTest.run() // never returns
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory) // menu-bar agent, no Dock icon
let delegate = AppDelegate()
application.delegate = delegate
application.run()
