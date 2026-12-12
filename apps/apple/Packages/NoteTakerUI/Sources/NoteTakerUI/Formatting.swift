import Foundation

enum Formatting {
    /// "Vandaag", "Gisteren", "10 dec", "10 dec 2025".
    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return String(localized: "Vandaag", bundle: .module) }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) {
            return String(localized: "Gisteren", bundle: .module)
        }
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return sameYear
            ? date.formatted(.dateTime.day().month(.abbreviated))
            : date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// "Vandaag 10:02".
    static func dayAndTime(_ date: Date) -> String {
        "\(day(date)) \(date.formatted(date: .omitted, time: .shortened))"
    }

    /// "45 s", "52 min", "1 u 24 min".
    static func length(_ seconds: Double) -> String {
        if seconds < 60 {
            return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.seconds], width: .abbreviated))
        }
        let minutes = (seconds / 60).rounded() * 60
        return Duration.seconds(minutes).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    /// Player and paragraph times: "4:05", "1:04:05".
    static func clock(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        let (h, m, sec) = (s / 3600, s / 60 % 60, s % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
