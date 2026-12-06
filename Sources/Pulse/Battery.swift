import Foundation
import IOKit

// MARK: - Battery (AppleSmartBattery in the IORegistry — no root needed)

struct BatterySample {
    var present = false
    var percent: Double = 0             // matches the macOS menu bar %
    var isCharging = false
    var externalPower = false
    var fullyCharged = false
    var watts: Double = 0               // + into the battery, − out of it
    var minutesTo80: Double? = nil      // nil = not charging, or already past 80%
    var minutesToFull: Double? = nil
    var minutesToEmpty: Double? = nil
    var adapterName: String? = nil
    var adapterWatts: Double? = nil
    var healthPercent: Double? = nil    // "Maximum Capacity" in System Settings
    var cycles: Int? = nil
    var temperatureC: Double? = nil
    var chargingSlowly = false          // macOS reports a slow-charging reason (heat, weak adapter…)
    var thermallyLimited = false

    enum Status { case charging, charged, paused, onBattery }
    var status: Status {
        if !externalPower { return .onBattery }
        if isCharging { return .charging }
        return fullyCharged || percent >= 99 ? .charged : .paused
    }

    var statusLabel: String {
        switch status {
        case .charging: return chargingSlowly ? "Charging slowly" : "Charging"
        case .charged: return "Charged"
        case .paused: return "Not charging"
        case .onBattery: return "On battery"
        }
    }
}

enum BatteryReader {
    static func read() -> BatterySample {
        var s = BatterySample()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return s }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return s }

        // Recent macOS keeps the mAh capacities only inside the nested BatteryData dictionary.
        let batteryData = d["BatteryData"] as? [String: Any] ?? [:]
        func num(_ k: String, in dict: [String: Any]? = nil) -> Double? {
            if let dict { return (dict[k] as? NSNumber)?.doubleValue }
            return ((d[k] ?? batteryData[k]) as? NSNumber)?.doubleValue
        }
        // macOS uses 65535 for "unknown" times
        func minutes(_ k: String) -> Double? {
            guard let m = num(k), m > 0, m < 65535 else { return nil }
            return m
        }

        guard (d["BatteryInstalled"] as? Bool) ?? true, let uiPct = num("CurrentCapacity") else { return s }
        s.present = true
        s.isCharging = (d["IsCharging"] as? Bool) ?? false
        s.externalPower = (d["ExternalConnected"] as? Bool) ?? false
        s.fullyCharged = (d["FullyCharged"] as? Bool) ?? false

        // Apple Silicon reports CurrentCapacity/MaxCapacity as % and the mAh in AppleRaw*;
        // older Intel Macs report mAh directly in CurrentCapacity/MaxCapacity.
        let maxField = num("MaxCapacity") ?? 100
        let rawMax = num("AppleRawMaxCapacity") ?? (maxField > 100 ? maxField : nil)
        let rawCur = num("AppleRawCurrentCapacity") ?? (maxField > 100 ? uiPct : nil)
        s.percent = maxField > 100 ? uiPct / maxField * 100 : uiPct

        // Amperage is the gauge's smoothed current, signed (negative while discharging).
        let mA = num("Amperage") ?? num("InstantAmperage") ?? 0
        let mV = num("Voltage") ?? num("AppleRawBatteryVoltage") ?? 0
        s.watts = mV * mA / 1_000_000

        if s.isCharging, mA > 0 {
            let toFull = minutes("AvgTimeToFull") ?? minutes("TimeRemaining")
            // Up to ~80% the charger runs near constant current, so remaining mAh ÷ current is
            // a good estimate. Past 80% it tapers — macOS's own time-to-full accounts for that.
            if s.percent < 80, let rawMax {
                let needed = (80 - s.percent) / 100 * rawMax
                var m = needed / mA * 60
                if let toFull { m = min(m, toFull) }
                s.minutesTo80 = m
            }
            if let toFull { s.minutesToFull = toFull }
            else if let rawMax, let rawCur {
                // No estimate from macOS: constant current to 80%, then roughly half speed.
                let cc = max(0, 0.8 * rawMax - rawCur) / mA * 60
                let taper = (rawMax - max(rawCur, 0.8 * rawMax)) / (mA * 0.5) * 60
                s.minutesToFull = cc + taper
            }
        } else if !s.externalPower {
            s.minutesToEmpty = minutes("AvgTimeToEmpty") ?? minutes("TimeRemaining")
        }

        if let a = d["AdapterDetails"] as? [String: Any] {
            s.adapterName = a["Name"] as? String ?? a["Description"] as? String
            s.adapterWatts = num("Watts", in: a)
        }
        if let nominal = num("NominalChargeCapacity"), let design = num("DesignCapacity"), design > 0 {
            s.healthPercent = min(100, nominal / design * 100)
        }
        s.cycles = (d["CycleCount"] as? NSNumber)?.intValue
        if let t = num("Temperature") { s.temperatureC = t / 100 }   // centi-°C
        if let c = d["ChargerData"] as? [String: Any] {
            s.chargingSlowly = (num("SlowChargingReason", in: c) ?? 0) != 0
            s.thermallyLimited = (num("TimeChargingThermallyLimited", in: c) ?? 0) > 0
        }
        return s
    }
}

extension Fmt {
    /// 95 → "1 h 35 m", 42 → "42 m"
    static func duration(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        if m < 60 { return "\(m) m" }
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) m"
    }
    /// 95 → "1:35" (compact, for the menu bar)
    static func clock(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return String(format: "%d:%02d", m / 60, m % 60)
    }
}
