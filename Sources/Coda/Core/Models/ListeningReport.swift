import Foundation

/// The span a listening report covers.
enum ListeningReportPeriod: String, CaseIterable, Identifiable, Hashable {
    case week, month, year, all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return String(localized: "周")
        case .month: return String(localized: "月")
        case .year: return String(localized: "年")
        case .all: return String(localized: "全部")
        }
    }

    /// The interval `offset` periods before the one containing `now`; nil for `.all`.
    func interval(offset: Int, now: Date = .now, calendar: Calendar = .current) -> DateInterval? {
        let component: Calendar.Component
        switch self {
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        case .all: return nil
        }
        guard let shifted = calendar.date(byAdding: component, value: -offset, to: now) else { return nil }
        return calendar.dateInterval(of: component, for: shifted)
    }

    /// "本周", "上周", "2026年12月"…
    func label(offset: Int, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let interval = interval(offset: offset, now: now, calendar: calendar) else {
            return String(localized: "全部时间")
        }
        switch (self, offset) {
        case (.week, 0): return String(localized: "本周")
        case (.week, 1): return String(localized: "上周")
        case (.month, 0): return String(localized: "本月")
        case (.year, 0): return String(localized: "今年")
        default: break
        }
        let start = interval.start
        let year = calendar.component(.year, from: start)
        switch self {
        case .week:
            let end = calendar.date(byAdding: .day, value: -1, to: interval.end) ?? interval.end
            let format = Date.FormatStyle(calendar: calendar).month(.defaultDigits).day()
            return "\(start.formatted(format)) – \(end.formatted(format))"
        case .month:
            return "\(year)年\(calendar.component(.month, from: start))月"
        case .year:
            return "\(year)年"
        case .all:
            return String(localized: "全部时间")
        }
    }
}

/// Totals and rankings for one period of the listening log.
struct ListeningReport {
    struct SongRank: Identifiable {
        let track: Track
        var plays: Int
        var seconds: TimeInterval
        var id: Int { track.id }
    }

    struct ArtistRank: Identifiable {
        let name: String
        var plays: Int
        var seconds: TimeInterval
        /// The artist's most-played song here, whose cover stands in for a photo.
        var coverURL: String?
        var id: String { name }
    }

    struct Bucket: Identifiable {
        let start: Date
        let label: String
        var seconds: TimeInterval
        var id: Date { start }
    }

    struct ProviderShare: Identifiable {
        let provider: MusicProvider
        var seconds: TimeInterval
        var id: MusicProvider { provider }
    }

    enum BucketUnit { case day, month, year }

    let period: ListeningReportPeriod
    let interval: DateInterval?
    let totalSeconds: TimeInterval
    let plays: Int
    let songCount: Int
    let artistCount: Int
    let activeDays: Int
    let longestStreak: Int
    let songs: [SongRank]
    let artists: [ArtistRank]
    let buckets: [Bucket]
    let bucketUnit: BucketUnit
    /// Seconds heard in each hour of the day, 0 to 23.
    let hours: [TimeInterval]
    let providers: [ProviderShare]
    /// The day with the most listening, and how much.
    let peakDay: (date: Date, seconds: TimeInterval)?

    var isEmpty: Bool { totalSeconds <= 0 }
    var minutes: Int { Int((totalSeconds / 60).rounded()) }
    var busiestHour: Int? {
        guard let max = hours.max(), max > 0 else { return nil }
        return hours.firstIndex(of: max)
    }

    init(events allEvents: [ListeningEvent], tracks: [Int: Track], period: ListeningReportPeriod,
         offset: Int, now: Date = .now, calendar: Calendar = .current) {
        self.period = period
        let interval = period.interval(offset: offset, now: now, calendar: calendar)
        self.interval = interval
        let events = allEvents.filter { event in
            tracks[event.trackID] != nil && (interval.map { $0.contains(event.startedAt) } ?? true)
        }

        totalSeconds = events.reduce(0) { $0 + $1.seconds }
        plays = events.filter(\.countsAsPlay).count

        var songs: [Int: SongRank] = [:]
        var artists: [String: ArtistRank] = [:]
        var providers: [MusicProvider: TimeInterval] = [:]
        var hours = [TimeInterval](repeating: 0, count: 24)
        var days: [Date: TimeInterval] = [:]
        for event in events {
            guard let track = tracks[event.trackID] else { continue }
            let play = event.countsAsPlay ? 1 : 0
            songs[track.id, default: SongRank(track: track, plays: 0, seconds: 0)].plays += play
            songs[track.id]?.seconds += event.seconds
            for name in Set(track.artists.map(\.name).filter { !$0.isEmpty }) {
                artists[name, default: ArtistRank(name: name, plays: 0, seconds: 0)].plays += play
                artists[name]?.seconds += event.seconds
            }
            providers[track.provider, default: 0] += event.seconds
            hours[calendar.component(.hour, from: event.startedAt)] += event.seconds
            days[calendar.startOfDay(for: event.startedAt), default: 0] += event.seconds
        }

        let rankedSongs = songs.values.sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }
        self.songs = rankedSongs
        songCount = songs.count
        // An artist's cover comes from their most-played song.
        var artistCovers: [String: String] = [:]
        artistCovers.reserveCapacity(artists.count)
        for song in rankedSongs {
            guard let cover = song.track.album.picUrl else { continue }
            for artist in song.track.artists where !artist.name.isEmpty {
                if artistCovers[artist.name] == nil {
                    artistCovers[artist.name] = cover
                }
            }
        }
        self.artists = artists.values.map { artist in
            var artist = artist
            artist.coverURL = artistCovers[artist.name]
            return artist
        }.sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }
        artistCount = artists.count
        self.providers = providers.map { ProviderShare(provider: $0.key, seconds: $0.value) }
            .sorted { $0.seconds > $1.seconds }
        self.hours = hours

        let activeDates = days.filter { $0.value >= 60 }.keys.sorted()
        activeDays = activeDates.count
        var longest = 0, run = 0
        var previous: Date?
        for day in activeDates {
            if let previous, calendar.date(byAdding: .day, value: 1, to: previous) == day { run += 1 } else { run = 1 }
            longest = max(longest, run)
            previous = day
        }
        longestStreak = longest
        peakDay = days.max { $0.value < $1.value }.map { ($0.key, $0.value) }

        // Buckets cover the whole period, empty ones included, so the chart keeps its shape.
        let span: DateInterval? = interval ?? events.map(\.startedAt).min().map { first in
            DateInterval(start: first, end: max(now, first))
        }
        let unit: BucketUnit
        switch period {
        case .week, .month: unit = .day
        case .year: unit = .month
        case .all:
            let years = span.map { calendar.dateComponents([.year], from: $0.start, to: $0.end).year ?? 0 } ?? 0
            unit = years >= 2 ? .year : .month
        }
        bucketUnit = unit
        buckets = Self.buckets(events: events, span: span, unit: unit, calendar: calendar)
    }

    private static func buckets(events: [ListeningEvent], span: DateInterval?, unit: BucketUnit,
                                calendar: Calendar) -> [Bucket] {
        guard let span else { return [] }
        let component: Calendar.Component
        switch unit {
        case .day: component = .day
        case .month: component = .month
        case .year: component = .year
        }
        var result: [Bucket] = []
        var index: [Date: Int] = [:]
        guard var cursor = calendar.dateInterval(of: component, for: span.start)?.start else { return [] }
        while cursor < span.end, result.count < 400 {
            index[cursor] = result.count
            let label: String
            switch unit {
            case .day: label = "\(calendar.component(.day, from: cursor))"
            case .month: label = "\(calendar.component(.month, from: cursor))月"
            case .year: label = "\(calendar.component(.year, from: cursor))"
            }
            result.append(Bucket(start: cursor, label: label, seconds: 0))
            guard let next = calendar.date(byAdding: component, value: 1, to: cursor) else { break }
            cursor = next
        }
        for event in events {
            guard let start = calendar.dateInterval(of: component, for: event.startedAt)?.start,
                  let i = index[start] else { continue }
            result[i].seconds += event.seconds
        }
        return result
    }
}

extension ListeningReport {
    /// A one-line character for when the listening happens.
    var listenerType: (title: String, detail: String)? {
        guard let hour = busiestHour else { return nil }
        let title: String
        switch hour {
        case 0..<5: title = String(localized: "深夜漫游者")
        case 5..<9: title = String(localized: "清晨唤醒者")
        case 9..<12: title = String(localized: "上午专注者")
        case 12..<14: title = String(localized: "午间放松派")
        case 14..<18: title = String(localized: "午后陪伴派")
        case 18..<22: title = String(localized: "夜晚沉浸者")
        default: title = String(localized: "夜猫子")
        }
        return (title, String(localized: "最常在 \(hour) 点听歌"))
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes >= 60 {
            let hours = minutes / 60, rest = minutes % 60
            return rest == 0 ? String(localized: "\(hours) 小时") : String(localized: "\(hours) 小时 \(rest) 分")
        }
        return String(localized: "\(minutes) 分钟")
    }
}
