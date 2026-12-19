import AppKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import ServiceManagement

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
//  Measured temperatures (SSD via NVMe SMART, CPU via SMC when published)
//  are read by readTemperatures() and decoded in Temperature.swift. They are
//  displayed, never triggers.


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
        // pmset -g therm reads this through IOPMCopyCPUPowerStatus; the
        // IOPMrootDomain registry property is not published on every Mac
        // (absent on the target laptop), so it is only the fallback.
        var status: Unmanaged<CFDictionary>?
        if IOPMCopyCPUPowerStatus(&status) == kIOReturnSuccess,
           let dict = status?.takeRetainedValue() as? [String: Any],
           let limit = dict[kIOPMCPUPowerLimitProcessorSpeedKey] as? Int {
            return limit
        }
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

    // MARK: - Measured temperatures (SensorBridge.c, decoded in Temperature.swift)

    static func readCPUTemperature() -> (celsius: Double, key: String)? {
        for key in TemperatureDecode.cpuKeys {
            var value = TGSMCValue()
            guard tg_smc_read(key, &value) == 0 else { continue }
            let type = fourCC(value.dataType)
            let size = min(Int(value.dataSize), 32)
            let bytes = withUnsafeBytes(of: value.bytes) { Array($0.prefix(size)) }
            if let c = TemperatureDecode.celsius(smcType: type, bytes: bytes) { return (c, key) }
        }
        return nil
    }

    static func readSSDTemperature() -> (celsius: Double, model: String)? {
        var drives = [TGNVMeTemp](repeating: TGNVMeTemp(), count: 4)
        let n = tg_nvme_temperatures(&drives, Int32(drives.count))
        guard n > 0 else { return nil }
        // Hottest drive with a valid reading.
        var best: (celsius: Double, model: String)?
        for drive in drives.prefix(Int(n)) {
            guard let c = TemperatureDecode.celsius(nvmeKelvin: Int(drive.kelvin)) else { continue }
            let model = withUnsafeBytes(of: drive.model) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if best == nil || c > best!.celsius { best = (c, model) }
        }
        return best
    }

    /// Can take a moment (NVMe SMART); call off the main thread in the app.
    static func readTemperatures() -> Temperatures {
        let cpu = readCPUTemperature()
        let ssd = readSSDTemperature()
        return Temperatures(cpuC: cpu?.celsius, cpuKey: cpu?.key,
                            ssdC: ssd?.celsius, ssdModel: ssd?.model, readAt: Date())
    }

    private static func fourCC(_ v: UInt32) -> String {
        let chars = [v >> 24, v >> 16, v >> 8, v].map { Character(UnicodeScalar(UInt8($0 & 0xFF))) }
        return String(chars)
    }

    // MARK: - CPU usage (host tick counters, no privileges)

    static func readCPUTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        return CPUTicks(user: UInt64(t.0), system: UInt64(t.1), idle: UInt64(t.2), nice: UInt64(t.3))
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
        let temps = Sensors.readTemperatures()
        if let c = temps.cpuC {
            print(String(format: "cpu_temp_c=%.2f (SMC %@)", c, temps.cpuKey ?? "?"))
        } else {
            print("cpu_temp_c=unavailable (no SMC CPU temperature key)")
        }
        if let s = temps.ssdC {
            print(String(format: "ssd_temp_c=%.2f (NVMe SMART, %@)", s, temps.ssdModel ?? ""))
        } else {
            print("ssd_temp_c=unavailable")
        }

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

    static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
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


// Approved triggers (owner, 2026-12-19): macOS serious/critical status, or the
// SSD above 72 C for two readings in a row (CooldownTrigger, Temperature.swift).
// xcpm level and CPU_Speed_Limit stay DIAGNOSTIC-ONLY: the index scale is
// undocumented and speed limiting has non-thermal causes.

/// Small log next to the laptop-monitor data: start, each reading, each alert
/// and the choice made. Keeps one previous file at about 500 KB.
enum TGLog {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("laptop-monitor/data", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("thermalguard.log")
    }()
    private static let queue = DispatchQueue(label: "thermalguard.log")

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
               size > 512_000 {
                let old = url.appendingPathExtension("1")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}

/// Start at login through ServiceManagement (macOS 13+): a real login item,
/// shown in System Settings > General > Login Items. No launchctl, no plist.
enum LoginItem {
    private static let optOutKey = "loginItemTurnedOffByUser"

    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }
    static var userOptedOut: Bool {
        get { UserDefaults.standard.bool(forKey: optOutKey) }
        set { UserDefaults.standard.set(newValue, forKey: optOutKey) }
    }

    static func registerAtLaunchIfWanted() -> String? {
        guard LoginItemPolicy.shouldRegisterAtLaunch(userOptedOut: userOptedOut,
                                                     alreadyEnabled: isEnabled) else { return nil }
        do { try SMAppService.mainApp.register(); return nil }
        catch { return error.localizedDescription }
    }

    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            userOptedOut = !on
            return nil
        } catch { return error.localizedDescription }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var thermalObserver: NSObjectProtocol?
    private var uiTestIndex = 0
    private let uiTestMode = CommandLine.arguments.contains("--ui-selftest")
    private var dialogShowing = false
    private var snoozedUntil: Date?
    private var trigger = CooldownTrigger()
    private var lastTicks: CPUTicks?
    private var cpuUsage: Double?
    private var diagItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var loginMenuItem: NSMenuItem!
    // Held for the app's lifetime: without it App Nap delays the one-minute
    // timer of this windowless menu-bar app (seen: a 2-minute alert at 4 min).
    private var activity: NSObjectProtocol?
    private let pollInterval: TimeInterval = 60
    // Temperatures are read off the main thread: an NVMe SMART read that
    // stalls must not freeze the menu or the alert. One read at a time.
    private let sensorQueue = DispatchQueue(label: "thermalguard.temperatures", qos: .utility)
    private var temperatureReadInFlight = false
    private var lastTemperatures: Temperatures?
    private var tempItems: [NSMenuItem] = []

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
        for _ in 0..<2 {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.isEnabled = false
            tempItems.append(item)
            menu.addItem(item)
        }
        diagItem.isEnabled = false
        menu.addItem(diagItem)
        let rule = NSMenuItem(title: "Cooldown offered when the SSD stays above 72 °C or macOS reports serious heat.", action: nil, keyEquivalent: "")
        rule.isEnabled = false
        menu.addItem(rule)
        menu.addItem(.separator())
        menu.addItem(checkItem)
        menu.addItem(simItem)
        loginMenuItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu

        if uiTestMode {
            lastTemperatures = Sensors.readTemperatures()
            DispatchQueue.main.async { self.presentOverheatDialog(Sensors.read(), simulated: true) }
            return
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Checks SSD temperature once a minute")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        TGLog.write("ThermalGuard \(version) started (pid \(getpid()))")
        if let problem = LoginItem.registerAtLaunchIfWanted() {
            TGLog.write("start at login not set up: \(problem)")
        }
        TGLog.write("login item status \(SMAppService.mainApp.status.rawValue) (1 = enabled)")
        refreshLoginItem()
        lastTicks = Sensors.readCPUTicks()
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

    @objc private func toggleLogin() {
        if let problem = LoginItem.set(!LoginItem.isEnabled) {
            showNotice(title: "Start at Login not changed", text: problem)
        }
        refreshLoginItem()
    }

    private func refreshLoginItem() {
        loginMenuItem?.state = LoginItem.isEnabled ? .on : .off
        loginMenuItem?.title = LoginItem.needsApproval
            ? "Start at Login (approve in System Settings > Login Items)" : "Start at Login"
    }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Manual simulated flow: shows the real dialog with a clear TEST marker.
    /// No admin prompt, no wake scheduling, no sleep - ever - in this mode.
    @objc private func simulate() {
        guard !dialogShowing else { return }
        presentOverheatDialog(Sensors.read(), simulated: true)
    }

    // MARK: - Evaluation

    private func evaluate() {
        if let now = Sensors.readCPUTicks() {
            if let before = lastTicks { cpuUsage = CPUUsage.busyPercent(from: before, to: now) }
            lastTicks = now
        }
        let reading = Sensors.read()
        updateStatus(reading)
        refreshLoginItem()
        refreshTemperatures()
        considerCooldown(reading)
    }

    /// Offers the cooldown when a trigger holds, unless snoozed or already showing.
    private func considerCooldown(_ reading: ThermalReading) {
        guard !dialogShowing else { return }
        if let until = snoozedUntil, Date() < until { return }
        guard let reason = trigger.reason(thermalState: reading.thermalState,
                                          ssdC: currentTemperatures()?.ssdC) else { return }
        TGLog.write("cooldown offered: \(reason)")
        presentOverheatDialog(reading, simulated: false, reason: reason)
    }

    private func refreshTemperatures() {
        guard !temperatureReadInFlight else { return }
        temperatureReadInFlight = true
        sensorQueue.async {
            let temps = Sensors.readTemperatures()
            DispatchQueue.main.async {
                self.temperatureReadInFlight = false
                self.lastTemperatures = temps
                self.trigger.recordSSD(temps.ssdC)
                let reading = Sensors.read()
                TGLog.write(ReadingLog.line(temps, cpuUsage: self.cpuUsage,
                                            streak: self.trigger.hotStreak,
                                            state: SelfTest.thermalStateName(reading.thermalState)))
                self.updateStatus(reading)
                self.considerCooldown(reading)
            }
        }
    }

    /// Latest temperatures, or nil once older than three polls (e.g. a stalled read).
    private func currentTemperatures() -> Temperatures? {
        guard let t = lastTemperatures,
              TemperatureDecode.isFresh(t, now: Date(), maxAge: pollInterval * 3) else { return nil }
        return t
    }

    private func updateStatus(_ r: ThermalReading) {
        let temps = currentTemperatures()
        for (item, line) in zip(tempItems, TemperatureDecode.describe(temps)) { item.title = line }
        var parts: [String] = [TemperatureDecode.menuBarText(temps, cpuUsage: cpuUsage)]
        switch r.thermalState {
        case .serious: parts.append("SERIOUS")
        case .critical: parts.append("CRITICAL")
        default: break
        }
        statusItem.button?.title = parts.joined(separator: " ")
        var diag: [String] = ["macOS status: \(SelfTest.thermalStateName(r.thermalState))"]
        if let u = cpuUsage { diag.append("CPU usage \(Int(u.rounded()))%") }
        if r.cpuSpeedLimit >= 0 { diag.append("speed limit \(r.cpuSpeedLimit)%") }
        if r.xcpmLevel >= 0 { diag.append("XCPM level \(r.xcpmLevel)") }
        diagItem.title = diag.joined(separator: " · ")
    }

    // MARK: - Dialog

    private func presentOverheatDialog(_ r: ThermalReading, simulated: Bool,
                                       reason: CooldownReason? = nil) {
        dialogShowing = true
        defer { dialogShowing = false }

        let alert = NSAlert()
        switch (simulated, reason) {
        case (true, _): alert.messageText = "TEST: simulated overheating"
        case (false, .ssdHot(let c)?):
            alert.messageText = String(format: "SSD is hot: %.0f °C (above 72 °C)", c)
        default: alert.messageText = "macOS reports elevated thermal conditions"
        }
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

        TGLog.write("cooldown choice: \(response == .alertFirstButtonReturn ? "sleep 10 minutes" : "continue (snoozed 10 minutes)")")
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
        var lines: [String] = TemperatureDecode.describe(currentTemperatures())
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
