import Foundation

//
//  Temperature.swift
//  ThermalGuard
//
//  Pure decoding and display of measured temperatures. No IOKit here, so
//  Tests/TemperatureTests compiles this file on its own.
//
//  Sources, as found on the target laptop (2026-12-19):
//  - SSD: NVMe SMART composite temperature, raw Kelvin. Readable without
//    privileges; this is the one real temperature sensor macOS exposes there.
//  - CPU: SMC keys TC0P/TC0D/... VirtualSMC publishes these only when its
//    SMCProcessor plugin is loaded. Without it the SMC has no T* keys and the
//    CPU reads "n/a"; nothing is guessed in its place.
//  - Battery "Temperature" stays raw diagnostics: it read 2931 in every one of
//    6,567 samples over 15 days, charging and discharging, so it is a fixed
//    value from the battery driver, not a sensor.
//

struct Temperatures {
    var cpuC: Double?
    var cpuKey: String?
    var ssdC: Double?
    var ssdModel: String?
    var readAt: Date
}

enum TemperatureDecode {

    /// SMC keys that hold CPU temperature, most representative first.
    static let cpuKeys = ["TC0P", "TC0D", "TC0E", "TC0F", "TCXC", "TC0H", "TC0C", "TC1C"]

    /// NVMe reports Kelvin; 0 means "not reported". Same bounds as SSD Probe.
    static func celsius(nvmeKelvin k: Int) -> Double? {
        guard (200...500).contains(k) else { return nil }
        return Double(k) - 273.15
    }

    /// Decodes an SMC temperature value. Returns nil for unknown types and
    /// for values that cannot be a running CPU (0 means the sensor is absent).
    static func celsius(smcType: String, bytes: [UInt8]) -> Double? {
        let value: Double
        switch smcType {
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            value = Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            value = Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            value = Double(Float(bitPattern: bits))
        case "ui8 ":
            guard !bytes.isEmpty else { return nil }
            value = Double(bytes[0])
        default:
            return nil
        }
        guard value.isFinite, value >= 1, value <= 125 else { return nil }
        return value
    }

    /// The reading is shown only while fresh; an old one is treated as missing.
    static func isFresh(_ t: Temperatures, now: Date, maxAge: TimeInterval) -> Bool {
        now.timeIntervalSince(t.readAt) <= maxAge
    }

    /// Menu-bar fragment, e.g. "SSD 78° CPU 62° 37%", or "temp n/a 37%".
    /// The CPU temperature, when the Mac publishes one, comes before usage.
    static func menuBarText(_ t: Temperatures?, cpuUsage: Double? = nil) -> String {
        var parts: [String] = []
        if let s = t?.ssdC { parts.append("SSD \(Int(s.rounded()))°") }
        if let c = t?.cpuC { parts.append("CPU \(Int(c.rounded()))°") }
        if parts.isEmpty { parts.append("temp n/a") }
        if let u = cpuUsage { parts.append("\(Int(u.rounded()))%") }
        return parts.joined(separator: " ")
    }

    /// Lines for the alert and the menu, naming each source.
    static func describe(_ t: Temperatures?) -> [String] {
        var lines: [String] = []
        if let c = t?.cpuC {
            lines.append(String(format: "CPU: %.0f °C (SMC %@)", c, t?.cpuKey ?? "?"))
        } else {
            lines.append("CPU: not available (this Mac's SMC publishes no CPU temperature)")
        }
        if let s = t?.ssdC {
            let model = (t?.ssdModel).flatMap { $0.isEmpty ? nil : $0 } ?? "NVMe"
            lines.append(String(format: "SSD (%@): %.0f °C (drive's own sensor, not the CPU)", model, s))
        } else {
            lines.append("SSD: not available")
        }
        return lines
    }
}

// MARK: - CPU usage (from host CPU tick counters)

struct CPUTicks: Equatable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64
}

enum CPUUsage {
    /// Busy share between two tick samples, 0...100. Nil when nothing elapsed
    /// or a counter went backwards (wrap or reset).
    static func busyPercent(from a: CPUTicks, to b: CPUTicks) -> Double? {
        guard b.user >= a.user, b.system >= a.system, b.idle >= a.idle, b.nice >= a.nice else { return nil }
        let busy = Double((b.user - a.user) + (b.system - a.system) + (b.nice - a.nice))
        let total = busy + Double(b.idle - a.idle)
        guard total > 0 else { return nil }
        return min(100, max(0, busy / total * 100))
    }
}

// MARK: - Cooldown trigger

enum CooldownReason: Equatable {
    case systemThermal(ProcessInfo.ThermalState)
    case ssdHot(celsius: Double)
}

/// Decides when to offer "Sleep 10 Minutes". Two triggers:
///  - macOS reports serious or critical thermal status, or
///  - the SSD stays above `ssdLimitC` for `ssdConsecutive` readings in a row
///    (one a minute), so a single spike does not interrupt work.
struct CooldownTrigger {
    var ssdLimitC: Double = 72
    var ssdConsecutive: Int = 2
    private(set) var hotStreak = 0

    /// Feed each new SSD reading (nil = unavailable, which breaks the streak).
    mutating func recordSSD(_ celsius: Double?) {
        if let c = celsius, c > ssdLimitC { hotStreak += 1 } else { hotStreak = 0 }
    }

    func reason(thermalState: ProcessInfo.ThermalState, ssdC: Double?) -> CooldownReason? {
        if thermalState == .serious || thermalState == .critical { return .systemThermal(thermalState) }
        if hotStreak >= ssdConsecutive, let c = ssdC, c > ssdLimitC { return .ssdHot(celsius: c) }
        return nil
    }
}

// MARK: - Start at login

enum LoginItemPolicy {
    /// At launch, register the login item unless the user turned it off from
    /// the menu, or it is already registered. Turning it off is remembered.
    static func shouldRegisterAtLaunch(userOptedOut: Bool, alreadyEnabled: Bool) -> Bool {
        !userOptedOut && !alreadyEnabled
    }
}

// MARK: - Log line

enum ReadingLog {
    /// One line per reading for ~/laptop-monitor/data/thermalguard.log.
    static func line(_ t: Temperatures, cpuUsage: Double?, streak: Int, state: String) -> String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "n/a" }
        return "reading ssd=\(f(t.ssdC)) cpu_temp=\(f(t.cpuC)) cpu_usage=\(f(cpuUsage)) ssd_hot_streak=\(streak) macos=\(state)"
    }
}
