import Foundation

// Unit tests for Temperature.swift. Build and run:
//   swiftc Sources/ThermalGuard/Temperature.swift Tests/TemperatureTests/main.swift -o /tmp/tg-tests && /tmp/tg-tests

var failures = 0
func check(_ ok: Bool, _ name: String, line: Int = #line) {
    if ok { print("PASS \(name)") } else { failures += 1; print("FAIL \(name) (line \(line))") }
}
func close(_ a: Double?, _ b: Double, _ tol: Double = 0.01) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tol
}

// NVMe Kelvin
check(close(TemperatureDecode.celsius(nvmeKelvin: 351), 77.85), "nvme 351 K is 77.85 C (reading seen on target laptop)")
check(close(TemperatureDecode.celsius(nvmeKelvin: 345), 71.85), "nvme 345 K is 71.85 C")
check(TemperatureDecode.celsius(nvmeKelvin: 0) == nil, "nvme 0 K means not reported")
check(TemperatureDecode.celsius(nvmeKelvin: 65535) == nil, "nvme 0xFFFF rejected")
check(TemperatureDecode.celsius(nvmeKelvin: 199) == nil, "nvme below 200 K rejected")

// SMC sp78: signed 8.8 fixed point, big-endian
check(close(TemperatureDecode.celsius(smcType: "sp78", bytes: [0x3E, 0x80]), 62.5), "sp78 0x3E80 is 62.5 C")
check(TemperatureDecode.celsius(smcType: "sp78", bytes: [0x00, 0x00]) == nil, "sp78 zero means absent sensor")
check(TemperatureDecode.celsius(smcType: "sp78", bytes: [0xFF, 0x00]) == nil, "sp78 negative rejected")
check(TemperatureDecode.celsius(smcType: "sp78", bytes: [0x3E]) == nil, "sp78 short buffer rejected")
// fpe2: unsigned 14.2
check(close(TemperatureDecode.celsius(smcType: "fpe2", bytes: [0x00, 0xC8]), 50), "fpe2 200/4 is 50 C")
// flt: little-endian Float32
let f = Float(55.25).bitPattern
let fb: [UInt8] = [UInt8(f & 0xFF), UInt8(f >> 8 & 0xFF), UInt8(f >> 16 & 0xFF), UInt8(f >> 24)]
check(close(TemperatureDecode.celsius(smcType: "flt ", bytes: fb), 55.25), "flt 55.25 decodes")
let nan = Float.nan.bitPattern
check(TemperatureDecode.celsius(smcType: "flt ", bytes: [UInt8(nan & 0xFF), UInt8(nan >> 8 & 0xFF), UInt8(nan >> 16 & 0xFF), UInt8(nan >> 24)]) == nil, "flt NaN rejected")
check(close(TemperatureDecode.celsius(smcType: "ui8 ", bytes: [70]), 70), "ui8 70 C")
check(TemperatureDecode.celsius(smcType: "ui8 ", bytes: [200]) == nil, "ui8 200 C rejected as implausible")
check(TemperatureDecode.celsius(smcType: "ch8*", bytes: [0x41, 0x42]) == nil, "unknown type rejected")
check(TemperatureDecode.cpuKeys.first == "TC0P", "TC0P tried first")

// Freshness
let t0 = Date(timeIntervalSince1970: 1_000_000)
let reading = Temperatures(cpuC: nil, cpuKey: nil, ssdC: 77.85, ssdModel: "ADATA SX6000LNP", readAt: t0)
check(TemperatureDecode.isFresh(reading, now: t0.addingTimeInterval(179), maxAge: 180), "reading fresh within max age")
check(!TemperatureDecode.isFresh(reading, now: t0.addingTimeInterval(181), maxAge: 180), "reading stale after max age")

// Display
check(TemperatureDecode.menuBarText(reading) == "SSD 78°", "menu bar shows SSD only when CPU missing")
check(TemperatureDecode.menuBarText(nil) == "temp n/a", "menu bar says n/a with no reading")
let both = Temperatures(cpuC: 61.6, cpuKey: "TC0P", ssdC: 40.2, ssdModel: "", readAt: t0)
check(TemperatureDecode.menuBarText(both) == "SSD 40° CPU 62°", "menu bar shows SSD then CPU")
check(TemperatureDecode.menuBarText(reading, cpuUsage: 36.6) == "SSD 78° 37%", "menu bar appends CPU usage")
check(TemperatureDecode.menuBarText(nil, cpuUsage: 5) == "temp n/a 5%", "usage shown even without temperatures")
let lines = TemperatureDecode.describe(reading)
check(lines.count == 2 && lines[0].hasPrefix("CPU: not available"), "describe says CPU unavailable")
check(lines[1] == "SSD (ADATA SX6000LNP): 78 °C (drive's own sensor, not the CPU)", "describe names SSD model")
check(TemperatureDecode.describe(both)[1].hasPrefix("SSD (NVMe):"), "empty model falls back to NVMe")
check(TemperatureDecode.describe(nil) == ["CPU: not available (this Mac's SMC publishes no CPU temperature)", "SSD: not available"], "describe with no reading")

// CPU usage from tick deltas
let a = CPUTicks(user: 100, system: 50, idle: 850, nice: 0)
check(close(CPUUsage.busyPercent(from: a, to: CPUTicks(user: 160, system: 90, idle: 950, nice: 0)), 50), "100 busy of 200 ticks is 50%")
check(close(CPUUsage.busyPercent(from: a, to: CPUTicks(user: 100, system: 50, idle: 950, nice: 0)), 0), "all idle is 0%")
check(close(CPUUsage.busyPercent(from: a, to: CPUTicks(user: 150, system: 100, idle: 850, nice: 10)), 100), "no idle is 100%")
check(CPUUsage.busyPercent(from: a, to: a) == nil, "no elapsed ticks gives nil")
check(CPUUsage.busyPercent(from: a, to: CPUTicks(user: 10, system: 50, idle: 900, nice: 0)) == nil, "counter going backwards gives nil")

// Cooldown trigger: SSD above 72 C for two readings in a row, or macOS serious/critical
var trig = CooldownTrigger()
trig.recordSSD(77.85)
check(trig.reason(thermalState: .nominal, ssdC: 77.85) == nil, "one hot SSD reading does not alert")
trig.recordSSD(76.85)
check(trig.reason(thermalState: .nominal, ssdC: 76.85) == .ssdHot(celsius: 76.85), "two hot readings in a row alert")
trig.recordSSD(72.0)
check(trig.hotStreak == 0 && trig.reason(thermalState: .nominal, ssdC: 72.0) == nil, "exactly 72 C is not above the limit and resets")
trig.recordSSD(80); trig.recordSSD(nil)
check(trig.hotStreak == 0, "an unavailable reading breaks the streak")
trig.recordSSD(80); trig.recordSSD(81)
check(trig.reason(thermalState: .nominal, ssdC: nil) == nil, "no alert without a current reading")
check(CooldownTrigger().reason(thermalState: .serious, ssdC: nil) == .systemThermal(.serious), "macOS serious alerts")
check(CooldownTrigger().reason(thermalState: .critical, ssdC: 40) == .systemThermal(.critical), "macOS critical alerts")
check(CooldownTrigger().reason(thermalState: .fair, ssdC: 40) == nil, "fair and cool does not alert")

// Start at login
check(LoginItemPolicy.shouldRegisterAtLaunch(userOptedOut: false, alreadyEnabled: false), "first launch registers")
check(!LoginItemPolicy.shouldRegisterAtLaunch(userOptedOut: true, alreadyEnabled: false), "turned off stays off")
check(!LoginItemPolicy.shouldRegisterAtLaunch(userOptedOut: false, alreadyEnabled: true), "already on is left alone")

// Log line
let logT = Temperatures(cpuC: nil, cpuKey: nil, ssdC: 77.85, ssdModel: "X", readAt: t0)
check(ReadingLog.line(logT, cpuUsage: 23.04, streak: 2, state: "nominal") == "reading ssd=77.8 cpu_temp=n/a cpu_usage=23.0 ssd_hot_streak=2 macos=nominal" || ReadingLog.line(logT, cpuUsage: 23.04, streak: 2, state: "nominal") == "reading ssd=77.9 cpu_temp=n/a cpu_usage=23.0 ssd_hot_streak=2 macos=nominal", "log line lists every reading")

print(failures == 0 ? "TEMPERATURE_TESTS_PASS" : "TEMPERATURE_TESTS_FAIL \(failures)")
exit(failures == 0 ? 0 : 1)
