import SwiftUI

// When the ring was worn, off or charging (from the shared core's `wear` block), and
// the warnings that come from it: ring off, a long time since the last sync.

struct WearStretch: Codable, Hashable {
    let start: Double
    let end: Double
    /// "off", "charging" or "unknown" (no signal either way)
    let kind: String
}

struct WearDay: Codable {
    var worn_min: Double?
    var off_min: Double?
    var charging_min: Double?
    var unknown_min: Double?
    var low_wear: Bool?
    var stretches: [WearStretch]?
}

struct WearBlock: Codable {
    var days: [String: WearDay]?
    /// The state at the newest data: "worn", "off" or "charging".
    var state: String?
    var since_unix: Double?
    var as_of_unix: Double?
    var last_worn_unix: Double?
}

enum WearFormat {
    /// "3h 12m", "45m"
    static func duration(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return m >= 60 ? "\(m / 60)h \(String(format: "%02d", m % 60))m" : "\(m)m"
    }
    static let clock: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "h:mm a"; return f
    }()
    static let dayClock: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEE h:mm a"; return f
    }()
    /// "2:14 PM" today, "Mon 2:14 PM" otherwise.
    static func time(_ unix: Double) -> String {
        let d = Date(timeIntervalSince1970: unix)
        return Calendar.current.isDateInToday(d) ? clock.string(from: d) : dayClock.string(from: d)
    }
}

/// The chosen day as one 24-hour bar: worn, off, charging, no signal.
struct WearDayCard: View {
    let wear: WearBlock?
    let day: String

    var body: some View {
        if let d = wear?.days?[day], let start = WorkoutFormat.day.date(from: day)?.timeIntervalSince1970 {
            let end = start + 86_400
            let dataEnd = min(end, wear?.as_of_unix ?? end)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ObsTag("When it was worn", icon: "circle.dashed")
                    Spacer()
                    if d.low_wear == true {
                        Text("MOSTLY OFF").font(Obs.label(10)).tracking(1.4).foregroundStyle(Obs.bad)
                    }
                }
                GeometryReader { geo in
                    let w = geo.size.width
                    let x = { (t: Double) in CGFloat((t - start) / 86_400) * w }
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4).fill(Obs.rule.opacity(0.35))
                        if dataEnd > start {
                            Rectangle().fill(Obs.signal.opacity(0.75)).frame(width: max(0, x(dataEnd)))
                        }
                        ForEach(d.stretches ?? [], id: \.self) { s in
                            Rectangle().fill(color(s.kind))
                                .frame(width: max(1, x(min(s.end, dataEnd)) - x(max(s.start, start))))
                                .offset(x: x(max(s.start, start)))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .frame(height: 18)
                HStack {
                    Text("12 AM"); Spacer(); Text("6 AM"); Spacer(); Text("12 PM"); Spacer(); Text("6 PM"); Spacer(); Text("12 AM")
                }
                .font(Obs.mono(9)).foregroundStyle(Obs.muted)
                VStack(spacing: 8) {
                    if let v = d.worn_min { ObsStat(label: "Worn", value: WearFormat.duration(v)) }
                    let off = (d.off_min ?? 0) - (d.charging_min ?? 0)
                    if off >= 1 { ObsStat(label: "Off", value: WearFormat.duration(off)) }
                    if let c = d.charging_min, c >= 1 { ObsStat(label: "Charging", value: WearFormat.duration(c)) }
                    if let u = d.unknown_min, u >= 15 { ObsStat(label: "No signal", value: WearFormat.duration(u)) }
                }
                legend
                if d.low_wear == true {
                    Text("Off for most of the day, so this day is left out of activity averages, the readiness activity balance and Apple Health.")
                        .font(Obs.mono(12)).foregroundStyle(Obs.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .obsCard()
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            swatch(Obs.signal.opacity(0.75), "Worn")
            swatch(color("off"), "Off")
            swatch(color("charging"), "Charging")
            swatch(color("unknown"), "No signal")
        }
    }

    private func swatch(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 10, height: 10)
            Text(label).font(Obs.mono(10)).foregroundStyle(Obs.ink2)
        }
    }

    private func color(_ kind: String) -> Color {
        switch kind {
        case "charging": return Obs.bad
        case "off": return Obs.alert.opacity(0.8)
        default: return Obs.muted.opacity(0.6)
        }
    }
}

/// Today's warnings: the ring off at the last sync, or no sync for a long time.
struct RingStatusBanner: View {
    let wear: WearBlock?
    let onSync: () -> Void

    private static let lastSyncKey = "ring.last-successful-sync-at"
    /// Warn once the last sync is older than this.
    static let syncWarnAfter: TimeInterval = 12 * 3600
    /// Past this, the ring's storage is the worry.
    static let storageWarnAfter: TimeInterval = 3 * 86_400

    private var lastSync: Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastSyncKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private var message: (title: String, detail: String)? {
        let now = Date()
        if let last = lastSync {
            let age = now.timeIntervalSince(last)
            if age > Self.storageWarnAfter {
                return ("Last synced \(ago(age))",
                        "Sync soon so nothing is lost: the ring's storage is limited. Tap to sync.")
            }
            if age > Self.syncWarnAfter {
                return ("Last synced \(ago(age))", "Tap to sync and bring today up to date.")
            }
        }
        if let wear, let state = wear.state, state != "worn", let since = wear.since_unix,
           let asOf = wear.as_of_unix, asOf - since >= 30 * 60 {
            let what = state == "charging" ? "Ring charging since" : "Ring off since"
            let asOfText = lastSync.map { "As of your last sync at \(WearFormat.time($0.timeIntervalSince1970))." } ?? "As of the latest data."
            return ("\(what) \(WearFormat.time(since))", "Put it back on to keep tracking. \(asOfText)")
        }
        return nil
    }

    private func ago(_ s: TimeInterval) -> String {
        let h = Int(s / 3600)
        if h < 48 { return "\(h) hours ago" }
        return "\(h / 24) days ago"
    }

    var body: some View {
        if let m = message {
            Button(action: onSync) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "circle.dashed").font(.system(size: 18)).foregroundStyle(Obs.bad)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(m.title).font(Obs.mono(14)).foregroundStyle(Obs.ink)
                        Text(m.detail).font(Obs.mono(12)).foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .obsCard(padding: 14)
            }
            .buttonStyle(.plain)
        }
    }
}
