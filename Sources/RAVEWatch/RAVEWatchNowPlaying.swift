import Foundation

/// Where playback is happening when a watch app supports both standalone
/// playback and remote-controlling the paired iPhone.
public enum RAVEWatchPlaybackSource: String, CaseIterable, Identifiable, Sendable {
    case watch
    case phone

    public var id: String { rawValue }
    public var title: String { self == .watch ? "Apple Watch" : "iPhone" }
    public var symbol: String { self == .watch ? "applewatch" : "iphone" }
}

/// A chapter marker carried inside a `RAVEWatchNowPlaying` snapshot.
public struct RAVEWatchChapter: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String?
    public let start: Double

    public init(id: String, title: String?, start: Double) {
        self.id = id
        self.title = title
        self.start = start
    }
}

/// Snapshot of the iPhone's now-playing state pushed over WatchConnectivity
/// application context. `publishedAt` + `rate` let the watch extrapolate
/// elapsed time between snapshots without polling.
public struct RAVEWatchNowPlaying: Equatable, Sendable {
    public let itemId: String
    public let serverId: Int?
    public let title: String
    public let subtitle: String
    public let chapterTitle: String?
    public let artworkURL: URL?
    public let position: Double
    public let duration: Double
    public let rate: Double
    public let publishedAt: Date
    public let chapters: [RAVEWatchChapter]

    public init(
        itemId: String,
        serverId: Int? = nil,
        title: String,
        subtitle: String,
        chapterTitle: String? = nil,
        artworkURL: URL? = nil,
        position: Double,
        duration: Double,
        rate: Double,
        publishedAt: Date = Date(),
        chapters: [RAVEWatchChapter] = []
    ) {
        self.itemId = itemId
        self.serverId = serverId
        self.title = title
        self.subtitle = subtitle
        self.chapterTitle = chapterTitle
        self.artworkURL = artworkURL
        self.position = position
        self.duration = duration
        self.rate = rate
        self.publishedAt = publishedAt
        self.chapters = chapters
    }

    public init?(dictionary dict: [String: Any]) {
        guard let title = dict["title"] as? String,
              let position = dict["position"] as? Double,
              let duration = dict["duration"] as? Double,
              let rate = dict["rate"] as? Double,
              let publishedAtRaw = dict["publishedAt"] as? Double else { return nil }
        self.itemId = (dict["itemId"] as? String) ?? (dict["episodeId"] as? String) ?? ""
        self.serverId = (dict["serverId"] as? NSNumber)?.intValue ?? (dict["serverId"] as? Int)
        self.title = title
        self.subtitle = (dict["subtitle"] as? String) ?? (dict["feedTitle"] as? String) ?? ""
        self.chapterTitle = dict["chapterTitle"] as? String
        self.artworkURL = (dict["artworkURL"] as? String).flatMap(URL.init(string:))
        self.position = position
        self.duration = duration
        self.rate = rate
        self.publishedAt = Date(timeIntervalSince1970: publishedAtRaw)
        self.chapters = (dict["chapters"] as? [[String: Any]] ?? []).compactMap { chapter in
            guard let id = chapter["id"] as? String,
                  let start = chapter["start"] as? Double else { return nil }
            let rawTitle = chapter["title"] as? String
            return RAVEWatchChapter(
                id: id,
                title: rawTitle.flatMap { $0.isEmpty ? nil : $0 },
                start: start
            )
        }
    }

    /// Serializes to a WatchConnectivity-safe property list dictionary.
    public func toDictionary() -> [String: Any] {
        var info: [String: Any] = [
            "itemId": itemId,
            "episodeId": itemId,
            "title": title,
            "subtitle": subtitle,
            "feedTitle": subtitle,
            "position": position,
            "duration": duration,
            "rate": rate,
            "publishedAt": publishedAt.timeIntervalSince1970,
            "chapters": chapters.map {
                [
                    "id": $0.id,
                    "title": $0.title ?? "",
                    "start": $0.start,
                ] as [String: Any]
            },
        ]
        if let serverId { info["serverId"] = serverId }
        if let chapterTitle { info["chapterTitle"] = chapterTitle }
        if let artworkURL { info["artworkURL"] = artworkURL.absoluteString }
        return info
    }

    /// Elapsed time extrapolated to `now`, matching how `MPNowPlayingInfoCenter`
    /// extrapolates playback between publishes.
    public func extrapolatedPosition(at now: Date = Date()) -> Double {
        guard duration > 0 else { return max(0, position + rate * now.timeIntervalSince(publishedAt)) }
        return min(duration, max(0, position + rate * now.timeIntervalSince(publishedAt)))
    }

    public func chapterIndex(at date: Date = Date()) -> Int {
        let pos = extrapolatedPosition(at: date)
        var result = -1
        for (index, chapter) in chapters.enumerated() {
            if pos >= chapter.start {
                result = index
            } else {
                break
            }
        }
        return result
    }
}
