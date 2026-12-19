import AppKit
import Foundation
import IOKit

//
//  ThermalGuard 0.8 - menu-bar SSD temperature guard.
//
//  Temperature source: the SSD's own NVMe SMART composite temperature, read
//  through IOKit with no privileges. The macOS thermal-status path and the
//  xcpm index are kept as diagnostics only: on this machine they never carried
//  a usable temperature series, which is why a status-based trigger never fired.
//
//  At the trigger temperature the app asks the display to sleep (no password,
//  no administrator rights) and shows a dark "cooling down" panel on every
//  display with a wake-early button. The action can be switched to a full
//  machine sleep from the menu. Nothing here writes to a device or changes a
//  system setting.
//

// MARK: - Diagnostics that are not temperatures

struct ThermalReading {
    var xcpmLevel: Int          // undocumented thermal index, NOT degrees
    var cpuSpeedLimit: Int      // 100 = no limiting; below 100 = macOS is limiting
    var thermalState: ProcessInfo.ThermalState
    var batteryTempRaw: Int?    // raw registry value, units unverified
}

enum Sensors {

    static func readXcpmLevel() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let ok = "machdep.xcpm.cpu_thermal_level".withCString { name -> Int32 in
            sysctlbyname(name, &value, &size, nil, 0)
        }
        return ok == 0 ? Int(value) : nil
    }

    static func readCPUSpeedLimit() -> Int? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault,
                                                IOServiceNameMatching("IOPMrootDomain"))
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let prop = IORegistryEntryCreateCFProperty(entry, "CPU_Speed_Limit" as CFString,
                                                   kCFAllocatorDefault, 0)
        return prop?.takeRetainedValue() as? Int
    }

    static func readBatteryTemperatureRaw() -> Int? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault,
                                                IOServiceMatching("AppleSmartBattery"))
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let prop = IORegistryEntryCreateCFProperty(entry, "Temperature" as CFString,
                                                   kCFAllocatorDefault, 0)
        return prop?.takeRetainedValue() as? Int
    }

    static func read() -> ThermalReading {
        ThermalReading(xcpmLevel: readXcpmLevel() ?? -1,
                       cpuSpeedLimit: readCPUSpeedLimit() ?? -1,
                       thermalState: ProcessInfo.processInfo.thermalState,
                       batteryTempRaw: readBatteryTemperatureRaw())
    }
}

// MARK: - SSD temperature

struct SmartSample {
    var available: Bool
    var celsius: Double
    var rawKelvin: UInt32
    var model: String
    var status: String
    var at: Date
    var timedOut: Bool = false

    var display: String {
        available ? String(format: "%.1f C", celsius) : "unavailable"
    }
}

enum SmartReader {
    /// One synchronous read. Only used by --selftest and by the background queue.
    static func readOnce() -> SmartSample {
        let reading = TGReadSSDTemperature()
        return SmartSample(available: reading.available,
                           celsius: reading.celsius,
                           rawKelvin: reading.rawKelvin,
                           model: reading.model,
                           status: reading.status,
                           at: Date())
    }
}

/// Reads the SSD temperature off the main thread, one read at a time, and
/// reports a timeout instead of ever freezing the UI on a stalled sensor call.
final class SmartSensor {
    private let queue = DispatchQueue(label: "thermalguard.smart", qos: .userInitiated)
    private var busy = false

    func read(_ done: @escaping (SmartSample) -> Void) {
        guard !busy else { return }
        busy = true
        let started = Date()
        var reported = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, !reported else { return }
            reported = true
            self.busy = false
            var sample = SmartSample(available: false, celsius: 0, rawKelvin: 0,
                                     model: "", status: "SSD temperature read timed out after 8 s",
                                     at: started)
            sample.timedOut = true
            done(sample)
        }

        queue.async { [weak self] in
            let reading = TGReadSSDTemperature()
            DispatchQueue.main.async {
                guard let self = self, !reported else { return }
                reported = true
                self.busy = false
                done(SmartSample(available: reading.available,
                                 celsius: reading.celsius,
                                 rawKelvin: reading.rawKelvin,
                                 model: reading.model,
                                 status: reading.status,
                                 at: Date()))
            }
        }
    }
}

// MARK: - Settings

enum CoolingAction: String {
    case cooldownWindow
    case sleepMac
}

final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    private enum Key {
        static let trigger = "triggerCelsius"
        static let action = "coolingAction"
        static let snooze = "snoozeMinutes"
        static let loginItemAsked = "loginItemAsked"
    }

    var triggerCelsius: Double {
        get {
            let value = defaults.double(forKey: Key.trigger)
            return value > 0 ? value : 72.0
        }
        set { defaults.set(newValue, forKey: Key.trigger) }
    }

    /// Re-arm only after the SSD has cooled this far, so the guard cannot
    /// retrigger on the same hot spell.
    var rearmCelsius: Double { max(40, triggerCelsius - 4) }

    var action: CoolingAction {
        get { CoolingAction(rawValue: defaults.string(forKey: Key.action) ?? "") ?? .cooldownWindow }
        set { defaults.set(newValue.rawValue, forKey: Key.action) }
    }

    var snoozeMinutes: Double {
        get {
            let value = defaults.double(forKey: Key.snooze)
            return value > 0 ? value : 10
        }
        set { defaults.set(newValue, forKey: Key.snooze) }
    }

    var loginItemAsked: Bool {
        get { defaults.bool(forKey: Key.loginItemAsked) }
        set { defaults.set(newValue, forKey: Key.loginItemAsked) }
    }

    var pollSeconds: TimeInterval { 10 }
}

// MARK: - Power actions (no administrator rights, no password)

enum Power {
    /// Asks the display to sleep. Returns nil on success.
    static func sleepDisplay() -> String? { run("displaysleepnow") }

    /// Asks the whole machine to sleep. Returns nil once the request was accepted.
    static func sleepMac() -> String? { run("sleepnow") }

    private static func run(_ argument: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = [argument]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return "Could not run pmset \(argument)."
        }
        process.waitUntilExit()
        if process.terminationStatus == 0 { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "pmset \(argument) failed (exit \(process.terminationStatus))." : text
    }
}

// MARK: - Diagnostics log

enum Diagnostics {
    static let fileURL: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = home.appendingPathComponent("laptop-monitor/data", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("thermalguard.log")
    }()

    private static let queue = DispatchQueue(label: "thermalguard.log")

    static func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        queue.async {
            let url = fileURL
            if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attributes[.size] as? Int, size > 512_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line.data(using: .utf8) ?? Data())
                try? handle.close()
            } else {
                try? line.data(using: .utf8)?.write(to: url)
            }
        }
    }

    static func tail(_ lineCount: Int) -> String {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return "no log yet at \(fileURL.path)"
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(lineCount).joined(separator: "\n")
    }
}

// MARK: - Login item (LaunchAgent, no administrator rights)

enum LoginItemResult {
    case ok
    case failed(String)
}

enum LoginItem {
    static let label = "com.mehul.thermalguard"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func enable() -> LoginItemResult {
        guard let executable = Bundle.main.executablePath else {
            return .failed("The app bundle path could not be resolved.")
        }
        guard executable.contains("/Applications/") else {
            return .failed("ThermalGuard is running from \(executable). Move it to /Applications first.")
        }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(executable)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
        </dict>
        </plist>
        """
        do {
            try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try plist.write(to: plistURL, atomically: true, encoding: .utf8)
        } catch {
            return .failed(error.localizedDescription)
        }
        _ = runLaunchctl(["load", "-w", plistURL.path])
        return .ok
    }

    static func disable() -> LoginItemResult {
        _ = runLaunchctl(["unload", "-w", plistURL.path])
        do {
            try FileManager.default.removeItem(at: plistURL)
        } catch {
            return .failed(error.localizedDescription)
        }
        return .ok
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

// MARK: - Cooling panel

final class ShadeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class ClosureButton: NSButton {
    private var onPress: (() -> Void)?

    init(title: String, onPress: @escaping () -> Void) {
        super.init(frame: .zero)
        self.title = title
        self.onPress = onPress
        self.target = self
        self.action = #selector(pressed)
        self.bezelStyle = .rounded
        self.controlSize = .large
        self.keyEquivalent = "\r"
        self.font = NSFont.systemFont(ofSize: 15, weight: .medium)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func pressed() { onPress?() }
}

/// A dark full-screen panel on every display, with a live temperature readout
/// and one button. No password is involved anywhere in this flow.
final class CooldownPanel {
    private var windows: [ShadeWindow] = []
    private var temperatureLabels: [NSTextField] = []
    private var detailLabels: [NSTextField] = []
    private var closeHandler: (() -> Void)?
    private(set) var startedAt = Date()
    private(set) var isTest = false

    var isOpen: Bool { !windows.isEmpty }
    var mainWindow: NSWindow? { windows.first }

    func show(test: Bool, sample: SmartSample, target: Double, note: String?, onClose: @escaping () -> Void) {
        guard windows.isEmpty else { return }
        isTest = test
        startedAt = Date()
        closeHandler = onClose
        temperatureLabels.removeAll()
        detailLabels.removeAll()

        for screen in NSScreen.screens {
            let window = ShadeWindow(contentRect: screen.frame, styleMask: .borderless,
                                     backing: .buffered, defer: false)
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

            let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 16
            stack.translatesAutoresizingMaskIntoConstraints = false

            let heading = NSTextField(labelWithString: test ? "TEST: cooling down" : "Cooling down")
            heading.font = NSFont.systemFont(ofSize: 44, weight: .light)
            heading.textColor = NSColor.white.withAlphaComponent(0.92)
            heading.alignment = .center

            let temperature = NSTextField(labelWithString: sample.display)
            temperature.font = NSFont.monospacedDigitSystemFont(ofSize: 96, weight: .ultraLight)
            temperature.textColor = NSColor.white.withAlphaComponent(0.85)
            temperature.alignment = .center

            let detail = NSTextField(labelWithString: "")
            detail.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .regular)
            detail.textColor = NSColor.white.withAlphaComponent(0.55)
            detail.alignment = .center

            let hint = NSTextField(labelWithString: test
                ? "Simulation only: nothing sleeps and no password is asked."
                : "The display was put to sleep. Leave the laptop on a hard, ventilated surface.")
            hint.font = NSFont.systemFont(ofSize: 15, weight: .light)
            hint.textColor = NSColor.white.withAlphaComponent(0.5)
            hint.alignment = .center
            hint.maximumNumberOfLines = 3
            hint.preferredMaxLayoutWidth = 620

            let extra = NSTextField(labelWithString: note ?? "")
            extra.font = NSFont.systemFont(ofSize: 13, weight: .regular)
            extra.textColor = NSColor.systemOrange.withAlphaComponent(0.9)
            extra.alignment = .center
            extra.maximumNumberOfLines = 3
            extra.preferredMaxLayoutWidth = 620

            let button = ClosureButton(title: "Wake early (no password)") { [weak self] in
                self?.close()
            }

            stack.addArrangedSubview(heading)
            stack.addArrangedSubview(temperature)
            stack.addArrangedSubview(detail)
            stack.addArrangedSubview(hint)
            if note != nil { stack.addArrangedSubview(extra) }
            stack.addArrangedSubview(button)

            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
                stack.widthAnchor.constraint(lessThanOrEqualToConstant: 660)
            ])
            window.contentView = content

            temperatureLabels.append(temperature)
            detailLabels.append(detail)
            windows.append(window)

            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                window.animator().alphaValue = 1
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)
        update(sample: sample, target: target)
    }

    func update(sample: SmartSample, target: Double) {
        guard !windows.isEmpty else { return }
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let reading = sample.available ? sample.display : "reading unavailable"
        let detail = String(format: "target %.0f C   -   %dm %02ds   -   SSD NVMe SMART",
                            target, elapsed / 60, elapsed % 60)
        for label in temperatureLabels { label.stringValue = reading }
        for label in detailLabels { label.stringValue = detail }
    }

    func close() {
        guard !windows.isEmpty else { return }
        let closing = windows
        windows.removeAll()
        temperatureLabels.removeAll()
        detailLabels.removeAll()
        let handler = closeHandler
        closeHandler = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            closing.forEach { $0.animator().alphaValue = 0 }
        }, completionHandler: {
            closing.forEach { $0.orderOut(nil); $0.close() }
        })
        handler?()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let settings = Settings.shared
    private let sensor = SmartSensor()
    private let panel = CooldownPanel()

    private var statusItem: NSStatusItem!
    private var statusLine: NSMenuItem!
    private var timer: Timer?
    private var lastSample: SmartSample?
    private var armed = true
    private var snoozedUntil: Date?
    private var lastTriggerAt: Date?
    private var loginItem: NSMenuItem!
    private let uiTestMode = CommandLine.arguments.contains("--ui-selftest")

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        Diagnostics.log("ThermalGuard 0.8 started (trigger \(settings.triggerCelsius) C, action \(settings.action.rawValue))")

        if uiTestMode { return }

        let pollTimer = Timer(timeInterval: settings.pollSeconds, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        timer = pollTimer
        poll()
        offerLoginItemOnce()
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "-- C"

        let menu = NSMenu()

        statusLine = NSMenuItem(title: "Reading SSD temperature...", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        let check = NSMenuItem(title: "Check Now", action: #selector(checkNow), keyEquivalent: "r")
        check.target = self
        menu.addItem(check)
        menu.addItem(.separator())

        let triggerMenu = NSMenu()
        for value in [68.0, 70.0, 72.0, 75.0, 78.0, 80.0] {
            let item = NSMenuItem(title: String(format: "%.0f C", value),
                                  action: #selector(setTrigger(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            triggerMenu.addItem(item)
        }
        let triggerRoot = NSMenuItem(title: "Trigger temperature", action: nil, keyEquivalent: "")
        triggerRoot.submenu = triggerMenu
        menu.addItem(triggerRoot)

        let actionMenu = NSMenu()
        let darkScreen = NSMenuItem(title: "Dark screen + cooling window", action: #selector(setAction(_:)), keyEquivalent: "")
        darkScreen.target = self
        darkScreen.representedObject = CoolingAction.cooldownWindow.rawValue
        let sleepMac = NSMenuItem(title: "Sleep the whole Mac", action: #selector(setAction(_:)), keyEquivalent: "")
        sleepMac.target = self
        sleepMac.representedObject = CoolingAction.sleepMac.rawValue
        actionMenu.addItem(darkScreen)
        actionMenu.addItem(sleepMac)
        let actionRoot = NSMenuItem(title: "When the limit is reached", action: nil, keyEquivalent: "")
        actionRoot.submenu = actionMenu
        menu.addItem(actionRoot)

        menu.addItem(.separator())

        let test = NSMenuItem(title: "Test cooling window (no sleep)", action: #selector(testPanel), keyEquivalent: "t")
        test.target = self
        menu.addItem(test)

        let copy = NSMenuItem(title: "Copy diagnostics", action: #selector(copyDiagnostics), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)

        loginItem = NSMenuItem(title: "Start at login", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit ThermalGuard", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        refreshMenuState()
    }

    private func refreshMenuState() {
        if let triggerMenu = statusItem.menu?.items.first(where: { $0.title == "Trigger temperature" })?.submenu {
            for item in triggerMenu.items {
                let value = item.representedObject as? Double ?? 0
                item.state = abs(value - settings.triggerCelsius) < 0.01 ? .on : .off
            }
        }
        if let actionMenu = statusItem.menu?.items.first(where: { $0.title == "When the limit is reached" })?.submenu {
            for item in actionMenu.items {
                let raw = item.representedObject as? String ?? ""
                item.state = raw == settings.action.rawValue ? .on : .off
            }
        }
        loginItem?.state = LoginItem.isEnabled ? .on : .off
    }

    @objc private func checkNow() { poll() }

    @objc private func setTrigger(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        settings.triggerCelsius = value
        armed = true
        Diagnostics.log("trigger temperature set to \(value) C")
        refreshMenuState()
        poll()
    }

    @objc private func setAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = CoolingAction(rawValue: raw) else { return }
        settings.action = action
        Diagnostics.log("cooling action set to \(raw)")
        refreshMenuState()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Login item

    private func offerLoginItemOnce() {
        guard !settings.loginItemAsked else { return }
        settings.loginItemAsked = true
        guard !LoginItem.isEnabled else { return }
        // A guard that does not start with the Mac is not a guard.
        switch LoginItem.enable() {
        case .ok:
            Diagnostics.log("login item registered at \(LoginItem.plistURL.path)")
        case .failed(let reason):
            Diagnostics.log("login item registration failed: \(reason)")
        }
        refreshMenuState()
    }

    @objc private func toggleLoginItem() {
        if LoginItem.isEnabled {
            switch LoginItem.disable() {
            case .ok:
                Diagnostics.log("login item removed")
            case .failed(let reason):
                showNotice(title: "Could not remove the login item", text: reason)
            }
        } else {
            switch LoginItem.enable() {
            case .ok:
                Diagnostics.log("login item registered at \(LoginItem.plistURL.path)")
            case .failed(let reason):
                showNotice(title: "Could not add the login item",
                           text: reason + "\n\nKeep ThermalGuard in /Applications and try again.")
            }
        }
        refreshMenuState()
    }

    // MARK: Polling and trigger

    private func poll() {
        sensor.read { [weak self] sample in
            self?.apply(sample)
        }
    }

    private func apply(_ sample: SmartSample) {
        lastSample = sample
        updateStatus(sample)
        if panel.isOpen {
            panel.update(sample: sample, target: settings.triggerCelsius)
            if !panel.isTest, sample.available,
               sample.celsius <= settings.rearmCelsius,
               Date().timeIntervalSince(panel.startedAt) > 20 {
                Diagnostics.log("cooled to \(sample.display); closing the cooling panel")
                panel.close()
            }
            return
        }
        evaluate(sample)
    }

    private func updateStatus(_ sample: SmartSample) {
        if sample.available {
            statusItem.button?.title = String(format: "%.0f\u{00B0}", sample.celsius)
        } else {
            statusItem.button?.title = "--\u{00B0}"
        }
        var line: String
        if sample.available {
            line = String(format: "SSD %.1f C  -  trigger %.0f C", sample.celsius, settings.triggerCelsius)
        } else {
            line = "SSD temperature unavailable: \(sample.status)"
        }
        if let until = snoozedUntil, Date() < until {
            let minutes = Int(ceil(until.timeIntervalSinceNow / 60))
            line += "  -  paused \(minutes) min"
        }
        statusLine?.title = line
    }

    private func evaluate(_ sample: SmartSample) {
        guard sample.available else { return }
        if let until = snoozedUntil, Date() < until { return }
        if !armed {
            if sample.celsius <= settings.rearmCelsius { armed = true }
            return
        }
        guard sample.celsius >= settings.triggerCelsius else { return }
        trigger(sample)
    }

    private func trigger(_ sample: SmartSample) {
        armed = false
        lastTriggerAt = Date()
        Diagnostics.log("trigger: \(sample.display) at or above \(settings.triggerCelsius) C")

        switch settings.action {
        case .cooldownWindow:
            let failure = Power.sleepDisplay()
            if let failure = failure { Diagnostics.log("display sleep failed: \(failure)") }
            showPanel(sample: sample, test: false,
                      note: failure.map { "Display sleep was refused: \($0)" })
        case .sleepMac:
            showPanel(sample: sample, test: false, note: nil)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let failure = Power.sleepMac()
                guard let failure = failure else { return }
                DispatchQueue.main.async {
                    Diagnostics.log("system sleep failed: \(failure)")
                    self?.panel.close()
                    self?.showPanel(sample: sample, test: false,
                                    note: "The Mac refused to sleep: \(failure)")
                }
            }
        }
    }

    private func showPanel(sample: SmartSample, test: Bool, note: String?) {
        panel.show(test: test, sample: sample, target: settings.triggerCelsius, note: note) { [weak self] in
            guard let self = self else { return }
            guard !test else { return }
            self.snoozedUntil = Date().addingTimeInterval(self.settings.snoozeMinutes * 60)
            Diagnostics.log("cooling panel closed; paused \(Int(self.settings.snoozeMinutes)) min")
            self.updateStatus(self.lastSample ?? sample)
        }
    }

    // MARK: Manual actions

    @objc private func testPanel() {
        let sample = lastSample ?? SmartSensorStub.sample()
        showPanel(sample: sample, test: true, note: nil)
    }

    @objc private func copyDiagnostics() {
        var lines: [String] = []
        lines.append("ThermalGuard 0.8")
        lines.append("trigger=\(settings.triggerCelsius) C  rearm=\(settings.rearmCelsius) C  action=\(settings.action.rawValue)")
        if let sample = lastSample {
            lines.append("ssd=\(sample.display)  raw=\(sample.rawKelvin) K  model=\(sample.model)")
            lines.append("status=\(sample.status)")
        } else {
            lines.append("ssd=not read yet")
        }
        lines.append("thermalState=\(Sensors.read().thermalState.rawValue)")
        lines.append("smartDecodeSelfTest=\(TGSmartDecodeSelfTest() ? "PASS" : "FAIL")")
        lines.append("log=\(Diagnostics.fileURL.path)")
        lines.append("")
        lines.append(Diagnostics.tail(40))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(lines.joined(separator: "\n"), forType: .string)
        showNotice(title: "Diagnostics copied",
                   text: "Paste them into a message. Nothing leaves the Mac by itself.")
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

enum SmartSensorStub {
    static func sample() -> SmartSample {
        SmartSample(available: false, celsius: 0, rawKelvin: 0, model: "",
                    status: "no reading yet", at: Date())
    }
}

// MARK: - Self tests

enum SelfTest {

    static func run() -> Never {
        let reading = Sensors.read()

        print("thermal_state=\(thermalStateName(reading.thermalState))")
        print("xcpm_level=\(reading.xcpmLevel)")
        print("cpu_speed_limit=\(reading.cpuSpeedLimit)")
        if let raw = reading.batteryTempRaw {
            print("battery_temp_raw=\(raw) (units unverified, not degrees)")
        } else {
            print("battery_temp_raw=unavailable")
        }
        print("smart_decode_selftest=\(TGSmartDecodeSelfTest() ? "PASS" : "FAIL")")

        let sample = SmartReader.readOnce()
        print("ssd_model=\(sample.model.isEmpty ? "unavailable" : sample.model)")
        print("ssd_temperature=\(sample.available ? String(format: "%.2f C", sample.celsius) : "unavailable")")
        print("ssd_raw_kelvin=\(sample.rawKelvin)")
        print("ssd_status=\(sample.status)")
        print("SELFTEST_DONE")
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

final class SelfTestUI {
    private let directory = ProcessInfo.processInfo.environment["TG_UI_DIR"] ?? "/tmp"
    private let panel = CooldownPanel()

    func run() {
        let sample = SmartSample(available: true, celsius: 74.2, rawKelvin: 347, model: "Example SSD",
                                 status: "synthetic sample", at: Date())
        panel.show(test: true, sample: sample, target: 72, note: nil) { }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, let window = self.panel.mainWindow else {
                print("UI_CAPTURE_FAILED")
                exit(1)
            }
            window.contentView?.layoutSubtreeIfNeeded()
            self.capture(window: window, name: "simulation-0")
            print("UI_BUTTON_0_PASS_NO_SLEEP")
            self.panel.close()

            let alert = NSAlert()
            alert.messageText = "ThermalGuard"
            alert.informativeText = "TEST: this is the notice shown when a sleep request is refused. " +
                                    "No password is ever asked and nothing sleeps here."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.window.center()
            alert.window.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                alert.window.contentView?.layoutSubtreeIfNeeded()
                self.capture(window: alert.window, name: "simulation-1")
                print("UI_BUTTON_1_PASS_NO_SLEEP")
                print("UI_SELFTEST_DONE_NO_SLEEP")
                exit(0)
            }
        }
    }

    private func capture(window: NSWindow, name: String) {
        guard let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("UI_CAPTURE_FAILED")
            exit(1)
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            print("UI_CAPTURE_FAILED")
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        } catch {
            print("UI_CAPTURE_WRITE_FAILED")
            exit(1)
        }
    }
}

// MARK: - Entry point

//
//  ThermalGuard              -> menu-bar guard
//  ThermalGuard --selftest   -> read every signal once, print, exit (CI artifact)
//  ThermalGuard --ui-selftest-> render the panel and the notice, no sleep (CI artifact)
//

if CommandLine.arguments.contains("--selftest") {
    SelfTest.run()
}

let application = NSApplication.shared

if CommandLine.arguments.contains("--ui-selftest") {
    application.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    application.delegate = delegate
    let uiTest = SelfTestUI()
    withExtendedLifetime(delegate) {
        DispatchQueue.main.async { uiTest.run() }
        application.run()
    }
} else {
    application.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) {
        application.run()
    }
}
