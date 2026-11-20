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
//  - batteryTempRaw: diagnostics only. Provider units unverified; never
//    converted or used as a trigger.
//  - thermalState: the ONLY trigger, serious or critical. Unsupported
//    hardware can return nominal permanently. Nominal is not proof of cooling.
//  On-device checks returned no CPU Celsius reading. This does not establish
//  that every possible sensor interface is unavailable.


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
    case requested
    case failed(String)
}

enum Cooldown {
    static func sleepWithWake(minutes: Int) -> CooldownResult {
        guard minutes == 10 else { return .failed("Unsupported duration. Nothing changed.") }
        // Static command only. Date is computed AFTER authentication, so time
        // spent answering the password prompt does not shorten the interval.
        // No user data, shell-eval, persistent helper or settings changes.
        let command = "when=$(/bin/date -v+10M '+%m/%d/%y %H:%M:%S') || exit 1; " +
            "/usr/bin/pmset schedule wakeorpoweron \"$when\" com.mehul.thermalguard || exit 1; " +
            "echo WAKE_SCHEDULED; /usr/bin/pmset sleepnow"
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"" + escaped + "\" with administrator privileges"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0 { return .requested }
            let text = String(data: data, encoding: .utf8) ?? ""
            return .failed(text.contains("WAKE_SCHEDULED")
                ? "A wake was scheduled, but the sleep request failed. The wake may remain scheduled for about 10 minutes from authorization."
                : "The request was cancelled or failed. Sleep was not confirmed. A wake event may remain if scheduling succeeded before the failure.")
        } catch {
            return .failed("Could not start the sleep request. Nothing changed.")
        }
    }
}

//
//  SelfTest.swift
//  ThermalGuard
//
//  --selftest: read every sensor once, print each result with its source,
//  and exit. Runs headless (no NSApplication), so CI macOS runners can
//  execute it as a runtime artifact. Missing diagnostics are reported rather
//  than treated as thermal-status trigger failure.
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
            print("note=diagnostic signals unavailable on this build host; they are not cooling triggers")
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


// Approved trigger: macOS serious/critical status only.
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
    private var thermalObserver: NSObjectProtocol?
    private var uiTestIndex = 0
    private let uiTestMode = CommandLine.arguments.contains("--ui-selftest")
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
        let caveat = NSMenuItem(title: "System status only. Reliability on this Mac unverified.", action: nil, keyEquivalent: "")
        caveat.isEnabled = false
        menu.addItem(caveat)
        let nominalCaveat = NSMenuItem(title: "Nominal may also mean unsupported, not confirmed cool.", action: nil, keyEquivalent: "")
        nominalCaveat.isEnabled = false
        menu.addItem(nominalCaveat)
        menu.addItem(.separator())
        menu.addItem(checkItem)
        menu.addItem(simItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu

        if uiTestMode {
            DispatchQueue.main.async { self.presentOverheatDialog(Sensors.read(), simulated: true) }
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) {
            [weak self] _ in self?.evaluate()
        }
        // Apple delivers notifications on a global queue. AppKit stays main.
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
            queue: .main) { [weak self] _ in self?.evaluate() }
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
        case .nominal: parts.insert("TG nominal*", at: 0)
        case .fair: parts.append("fair")
        case .serious: parts.append("SERIOUS")
        case .critical: parts.append("CRITICAL")
        @unknown default: parts.insert("TG unknown", at: 0)
        }
        statusItem.button?.title = parts.isEmpty ? "TG" : parts.joined(separator: " ")
    }

    // MARK: - Dialog

    private func presentOverheatDialog(_ r: ThermalReading, simulated: Bool) {
        dialogShowing = true
        defer { dialogShowing = false }

        let alert = NSAlert()
        alert.messageText = simulated ? "TEST: simulated overheating"
                                      : "macOS reports elevated thermal conditions"
        var body = describe(reading: r)
        if simulated {
            body = "This is a simulation to preview the alert and buttons. " +
                   "Nothing will sleep, no wake will be scheduled, and no " +
                   "password will be asked, whichever button you pick.\n\n" + body
        } else {
            body += "\n\nSleep requests a wake about 10 minutes later. Earlier scheduled wakes, the lid, power state and firmware may affect waking. Save your work first."
        }
        alert.informativeText = body
        alert.alertStyle = simulated ? .warning : .critical
        alert.addButton(withTitle: "Sleep 10 Minutes") // first = default
        alert.addButton(withTitle: "Continue")

        NSApp.activate(ignoringOtherApps: true)
        if uiTestMode {
            alert.window.center()
            let captureTimer = Timer(timeInterval: 1.0, repeats: false) { _ in
                self.captureAlert(alert, name: "simulation-\(self.uiTestIndex)")
                alert.buttons[self.uiTestIndex].performClick(nil)
            }
            RunLoop.main.add(captureTimer, forMode: .common)
        }
        let response = alert.runModal()
        if uiTestMode {
            let expected: NSApplication.ModalResponse = uiTestIndex == 0 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            guard response == expected else { print("UI_RESPONSE_FAILED"); exit(1) }
            print("UI_BUTTON_\(uiTestIndex)_PASS_NO_SLEEP")
            uiTestIndex += 1
            if uiTestIndex < 2 {
                DispatchQueue.main.async { self.presentOverheatDialog(Sensors.read(), simulated: true) }
            } else {
                print("UI_SELFTEST_DONE_NO_SLEEP")
                exit(0)
            }
            return
        }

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
            case .requested:
                snoozedUntil = Date().addingTimeInterval(60)
            case .failed(let detail):
                snoozedUntil = Date().addingTimeInterval(60)
                showNotice(title: "Sleep not confirmed", text: detail)
            }
        } else {
            // Continue: snooze warnings for 10 minutes.
            snoozedUntil = Date().addingTimeInterval(10 * 60)
        }
    }

    private func describe(reading r: ThermalReading) -> String {
        var lines: [String] = []
        switch r.thermalState {
        case .nominal:
            lines.append("Reported macOS status: nominal (also returned when unsupported; not proof the laptop is cool)")
        case .fair: lines.append("Reported macOS status: fair")
        case .serious: lines.append("Reported macOS status: serious")
        case .critical: lines.append("Reported macOS status: critical")
        @unknown default: lines.append("Reported macOS status: unknown; cooling trigger unavailable")
        }
        if r.xcpmLevel >= 0 {
            lines.append("Thermal level: \(r.xcpmLevel) (macOS thermal index, not degrees)")
        }
        if r.cpuSpeedLimit >= 0, r.cpuSpeedLimit < 100 {
            lines.append("CPU speed limit: \(r.cpuSpeedLimit)% - macOS is limiting performance")
        }
        return lines.joined(separator: "\n")
    }

    private func captureAlert(_ alert: NSAlert, name: String) {
        guard let view = alert.window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("UI_CAPTURE_FAILED"); exit(1)
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
        let directory = ProcessInfo.processInfo.environment["TG_UI_DIR"] ?? "/tmp"
        do { try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")) }
        catch { print("UI_CAPTURE_WRITE_FAILED"); exit(1) }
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
