import Foundation
import RAVEMediaCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// A small, versioned UTF-8 JSON boundary keeps JNI independent of Swift's ABI.
// Calls run on the Android worker executor, never on its UI or OpenXR thread.
// The envelope, the deadline and the C entry points are in QuestBoundary.swift.
struct Command: Decodable, Sendable {
    var protocolVersion: Int?
    let operation: String
    /// Echoed back, so the caller can match a reply to its request.
    var requestID: String?
    /// Overrides the operation's overall deadline.
    var deadlineMillis: Int?
    var server: String?
    var authorization: String?
    /// Overrides the device id read from `authorization`.
    var deviceID: String?
    var userID: String?
    var itemID: String?
    var username: String?
    var password: String?
    var text: String?
    var quality: LibraryStreamQuality?
    var position: Double?
    var paused: Bool?
    var playSessionID: String?
    /// The player's own playback, which outlives the server streams it plays through.
    var sessionKey: String?
    var playMethod: String?
    var transcoding: Bool?
    var sourceID: String?
    var trackIndex: Int?
    var waiting: Bool?
    var hasFrame: Bool?
    /// The player has been ready to play this stream at least once.
    var started: Bool?
    var sourceBitrate: Int?
    var startIndex: Int?
    var limit: Int?
    var parentID: String?
    var seriesID: String?
    var seasonID: String?
    var itemType: String?
    var itemTypes: [String]?
    var recursive: Bool?
    var sortBy: String?
    var sortDescending: Bool?
    var favorite: Bool?
    var played: Bool?
    /// When an offline position was recorded, as seconds since 1970.
    var watchedAt: Double?
    var segments: [LibraryMediaSegment]?
    var currentTime: Double?
    /// What the device can decode; without it every file is assumed to play.
    var capabilities: DeviceCapabilities?
    var audioIndex: Int?
    var audioLanguage: String?
    var audioPreference: LibraryAudioPreference?
    /// The throughput the player has measured, bits a second.
    var linkBitrate: Int?
    /// What the current stream's sound costs, bits a second.
    var audioBitrate: Int?
    var subtitleIndex: Int?
    var forceRemux: Bool?
    var forceAudioConversion: Bool?
    var forceVideoConversion: Bool?
    /// Play spatial video as the file has it (one eye) instead of having it converted.
    var flat: Bool?
    var stashKey: String?
    var page: Int?
    var duration: Double?
    var controlsVisible: Bool?

    /// How long the whole command may take, in milliseconds.
    var deadline: Int {
        if let deadlineMillis { return min(max(deadlineMillis, 50), 600_000) }
        return switch operation {
        case "health", "parseSubtitles", "skip", "stall", "seekGrace": 5_000
        case "started", "progress", "stopped", "stopEncoding": 15_000
        case "home": 45_000
        case "playback", "mediaInfo": 60_000
        case "subtitles", "subtitleFile": 120_000
        default: 30_000
        }
    }
}
private struct Item: Decodable, Sendable {
    let Id: String
    let Name: String?
    let RunTimeTicks: Int64?
    let Video3DFormat: String?
    let UserData: UserData?
    let MediaSources: [Source]?
    let itemType: String?
    let ParentId: String?
    let Overview: String?
    let ProductionYear: Int?
    let DateCreated: String?
    let SeriesName: String?
    let SeriesId: String?
    let SeasonId: String?
    let ParentIndexNumber: Int?
    let IndexNumber: Int?
    let ImageTags: [String: String]?
    let SeriesPrimaryImageTag: String?
    let BackdropImageTags: [String]?
    let CanDownload: Bool?
    let Chapters: [Chapter]?
    let Genres: [String]?
    let CommunityRating: Double?
    let OfficialRating: String?
    let ChildCount: Int?

    private enum CodingKeys: String, CodingKey {
        case Id, Name, RunTimeTicks, Video3DFormat, UserData, MediaSources
        case itemType = "Type"
        case ParentId, Overview, ProductionYear, DateCreated, SeriesName, SeriesId, SeasonId, ParentIndexNumber
        case IndexNumber, ImageTags, SeriesPrimaryImageTag, BackdropImageTags, CanDownload, Chapters
        case Genres, CommunityRating, OfficialRating, ChildCount
    }
}
private struct UserData: Codable, Sendable {
    let PlaybackPositionTicks: Int64?
    let Played: Bool?
    let IsFavorite: Bool?
    let LastPlayedDate: String?
    let UnplayedItemCount: Int?
}
private struct Source: Codable, Sendable {
    let Id: String
    let Container: String?
    let Bitrate: Int?
    let Size: Int64?
    let MediaStreams: [Stream]?
}
private struct Stream: Codable, Sendable {
    let Index: Int?
    let Width: Int?
    let Height: Int?
    let Codec: String?
    let `Type`: String?
    let Language: String?
    let DisplayTitle: String?
    let IsDefault: Bool?
    let IsForced: Bool?
    let Title: String?
    let Profile: String?
    let BitDepth: Int?
    let BitRate: Int?
    let PixelFormat: String?
    let VideoRangeType: String?
    let Channels: Int?
    let IsExternal: Bool?
    let AudioSpatialFormat: String?
    let ChannelLayout: String?
    let SampleRate: Int?
    let RealFrameRate: Double?
    let AverageFrameRate: Double?
    let DvProfile: Int?
}
/// What the server says it is doing for one of its sessions (GET Sessions).
private struct ServerSession: Decodable {
    struct Transcoding: Decodable {
        let IsVideoDirect: Bool?
        let IsAudioDirect: Bool?
        let VideoCodec: String?
        let AudioCodec: String?
        let AudioChannels: Int?
        let Bitrate: Int?
        let Width: Int?
        let Height: Int?
        let HardwareAccelerationType: String?
        let TranscodeReasons: [String]?
    }
    let TranscodingInfo: Transcoding?
}
private struct Page: Decodable { let Items: [Item]; let TotalRecordCount: Int? }
private struct SegmentPage: Decodable { let Items: [Segment]? }
private struct Segment: Decodable {
    let `Type`: String
    let StartTicks: Int64?
    let EndTicks: Int64?
}
private struct Chapter: Decodable { let Name: String?; let StartPositionTicks: Int64? }
private struct AuthResult: Decodable {
    struct User: Decodable { let Id: String; let Name: String? }
    let User: User
    let AccessToken: String
    let ServerId: String?
}
/// The Convolution plugin's answer for spatial video (GET Spatial/{id}).
private struct SpatialStream: Decodable {
    let spatial: Bool
    let playlist: String?
    let video3DFormat: String?
    let width: Int?
    let height: Int?
    let bitsPerSecond: Int?
}
private struct StashResponse<Value: Decodable>: Decodable { let data: Value }

/// What an item list carries: enough to draw a card and its detail page.
private let itemFields = "MediaSources,MediaStreams,Overview,ImageTags,DateCreated,ProductionYear,SeriesName,ParentId,ParentIndexNumber,IndexNumber,DatePlayed,CanDownload,Genres,ChildCount"
private let browsableTypes: Set<String> = ["Movie", "Series", "Season", "Episode", "BoxSet"]
private let sortKeys: Set<String> = ["SortName", "DateCreated", "PremiereDate", "DatePlayed", "ProductionYear",
                                     "CommunityRating", "SeriesSortName,ParentIndexNumber,IndexNumber"]

private func seconds(_ ticks: Int64?) -> Double { Double(ticks ?? 0) / 10_000_000 }

private func itemJSON(_ item: Item) -> [String: Any] {
    var value: [String: Any] = [
        "id": item.Id, "name": item.Name ?? "Untitled",
        "position": seconds(item.UserData?.PlaybackPositionTicks),
        "duration": seconds(item.RunTimeTicks),
        "stereo": item.Video3DFormat ?? "Mono", "type": item.itemType ?? "Movie",
        "overview": item.Overview ?? "", "year": item.ProductionYear ?? 0,
        "dateCreated": item.DateCreated ?? "", "series": item.SeriesName ?? "",
        "seriesID": item.SeriesId ?? "", "seasonID": item.SeasonId ?? "",
        "season": item.ParentIndexNumber ?? 0, "episode": item.IndexNumber ?? 0,
        "played": item.UserData?.Played ?? false, "favorite": item.UserData?.IsFavorite ?? false,
        "lastPlayed": item.UserData?.LastPlayedDate ?? "",
        "canDownload": item.CanDownload ?? false,
        "parentID": item.ParentId ?? "",
        "hasPoster": item.ImageTags?["Primary"] != nil,
        "childCount": item.ChildCount ?? 0, "unplayedCount": item.UserData?.UnplayedItemCount ?? 0,
        "genres": item.Genres ?? [],
    ]
    // A season is numbered by its own index, not by its parent's.
    if item.itemType == "Season" { value["season"] = item.IndexNumber ?? 0 }
    if let tag = item.ImageTags?["Primary"] { value["imageTag"] = tag }
    if let tag = item.SeriesPrimaryImageTag { value["seriesImageTag"] = tag }
    if let tag = item.BackdropImageTags?.first { value["backdropTag"] = tag }
    if let rating = item.CommunityRating { value["communityRating"] = rating }
    if let rating = item.OfficialRating { value["officialRating"] = rating }
    return value
}

/// Jellyfin writes seven fraction digits, which `ISO8601DateFormatter` refuses.
func jellyfinDate(_ text: String?) -> Date? {
    guard var text else { return nil }
    if let dot = text.firstIndex(of: ".") {
        let rest = text[text.index(after: dot)...]
        let zone = rest.firstIndex { !$0.isNumber } ?? rest.endIndex
        text = String(text[..<dot]) + String(rest[zone...])
    }
    return ISO8601DateFormatter().date(from: text)
}

/// Stall state per player session, so the settle time after a quality step
/// holds across the new server stream, which in turn gets its own startup
/// allowance.
actor StallDecisions {
    static let shared = StallDecisions()
    private struct State {
        var monitor = StreamStallMonitor()
        var stream: String
        var streamStarted: Date
        var lastStep = Date.distantPast
        /// The player has had enough of this stream to play it.
        var started = false
    }
    private var sessions: [String: State] = [:]

    func update(_ c: Command, now: Date = Date()) -> LibraryStreamQuality? {
        let key = c.sessionKey ?? c.playSessionID ?? ""
        let stream = c.playSessionID ?? ""
        if c.operation == "stopped" { sessions.removeValue(forKey: key); return nil }
        if c.operation == "started" { sessions[key] = State(stream: stream, streamStarted: now); return nil }
        // Only the player's own waiting state feeds the monitor: a progress
        // report says nothing about it and would cut a stall short.
        guard c.operation == "stall" || c.operation == "seekGrace" else { return nil }
        var state = sessions[key] ?? State(stream: stream, streamStarted: now)
        if state.stream != stream { state.stream = stream; state.streamStarted = now; state.started = false }
        if c.operation == "seekGrace" {
            state.monitor.restartGrace(at: now)
            // A seek or a return to the player before it started loads anew.
            if !state.started { state.streamStarted = now }
            sessions[key] = state
            return nil
        }
        // Until playback has started there is nothing to rebuffer: the first
        // buffer gets the startup allowance (a server's encoder needs long),
        // not the stall rules.
        let started = c.started ?? c.hasFrame ?? false
        // The player loads the stream anew, after an error say.
        if !started, state.started { state.started = false; state.streamStarted = now }
        var stalled = false
        if started {
            state.started = true
            stalled = state.monitor.update(waiting: c.waiting ?? false, at: now)
        } else {
            state.monitor.restartGrace(at: now)
        }
        let allowance = StreamStallMonitor.startupTimeout(transcoding: c.transcoding ?? false)
        let startup = !started && now.timeIntervalSince(state.streamStarted) >= allowance
        if !(c.paused ?? false), now.timeIntervalSince(state.lastStep) >= StreamStallMonitor.settleTime, stalled || startup {
            state.lastStep = now
            state.monitor.noteStepped(at: now)
            sessions[key] = state
            return Self.step(c)
        }
        sessions[key] = state
        return nil
    }

    /// The level to fall to. Where the link was measured it has to carry the
    /// picture and the sound together, so levels that can't are passed over;
    /// at the bottom, the same level is asked for again with less sound.
    private static func step(_ c: Command) -> LibraryStreamQuality? {
        let next = LibraryStreamQuality.stepDown(from: c.quality, sourceBitrate: c.sourceBitrate)
        guard let link = c.linkBitrate, link > 0, let sound = c.audioBitrate else { return next }
        let usable = link / 5 * 4
        guard var level = next else {
            let video = c.quality?.maxBitrate ?? c.sourceBitrate ?? 0
            return sound > PlaybackPlanner.stereoCeiling && video + sound > usable ? c.quality : nil
        }
        let least = min(sound, PlaybackPlanner.surroundCeiling)
        while (level.maxBitrate ?? 0) + least > usable,
              let lower = LibraryStreamQuality.stepDown(from: level, sourceBitrate: c.sourceBitrate) {
            level = lower
        }
        return level
    }
}

/// Letters, digits and dashes: what Jellyfin's ids, session ids and our own are made of.
private func requireID(_ value: String?) throws -> String {
    guard let value, !value.isEmpty, value.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
        throw CoreFailure.invalidCommand
    }
    return value
}

/// This installation's Jellyfin device id: the one the authorization header
/// signs in with, so a stream's transcode job is filed under the same device.
func deviceID(in command: Command) -> String? {
    if let given = command.deviceID { return try? requireID(given) }
    guard let header = command.authorization, let start = header.range(of: "DeviceId=\"") else { return nil }
    let value = header[start.upperBound...].prefix { $0 != "\"" }
    return try? requireID(String(value))
}

private func pageJSON(_ page: Page, start: Int) -> [String: Any] {
    let count = page.Items.count
    let total = page.TotalRecordCount ?? (start + count)
    let next: Any = count == 0 || start + count >= total ? NSNull() : start + count
    return ["items": page.Items.map(itemJSON), "startIndex": start, "totalCount": total, "nextStartIndex": next]
}

private func pageQuery(_ c: Command) -> [URLQueryItem] {
    [URLQueryItem(name: "StartIndex", value: String(max(0, c.startIndex ?? 0))),
     URLQueryItem(name: "Limit", value: String(min(100, max(1, c.limit ?? 40))))]
}

func execute(_ c: Command) async throws -> [String: Any] {
    if c.operation == "health" {
        return ["core": "Swift", "subtitleFormats": ["srt", "vtt"]]
    }
    guard c.protocolVersion == nil || c.protocolVersion == questProtocolVersion else { throw CoreFailure.invalidCommand }
    if c.operation == "parseSubtitles" {
        return try subtitleJSON(c.text ?? "")
    }
    if c.operation == "skip" {
        let candidates = c.segments ?? []
        guard let segment = LibrarySegmentSkipPolicy.offered(at: c.currentTime ?? 0,
                                                             controlsVisible: c.controlsVisible ?? true,
                                                             in: candidates) else { return ["segment": NSNull()] }
        return ["segment": ["kind": segment.kind.rawValue,
                            "title": segment.skipTitle,
                            "target": LibrarySegmentSkipPolicy.target(for: segment, duration: c.duration ?? 0)] as [String: Any]]
    }
    if ["stall", "seekGrace"].contains(c.operation) {
        let next = await StallDecisions.shared.update(c)
        return ["next": next?.rawValue ?? ""]
    }
    guard let server = c.server, let url = URL(string: server),
          ["http", "https"].contains(url.scheme), url.host != nil else { throw CoreFailure.invalidCommand }
    if ["stashPictures", "stashAlbums", "stashTest"].contains(c.operation) {
        return try await stash(c, server: url)
    }
    return try await jellyfin(c, client: JellyfinHTTP(baseURL: url, authorization: c.authorization ?? ""))
}

private func stash(_ c: Command, server url: URL) async throws -> [String: Any] {
    if c.operation == "stashTest" {
        let version = try await stashData(c, server: url, query: "query { version { version } }", variables: nil,
                                          as: StashVersion.self)
        return ["version": version.version.version ?? ""]
    }
    let albums = c.operation == "stashAlbums"
    let query = albums ? StashPhotoGraphQL.galleries : StashPhotoGraphQL.images
    let limit = min(max(c.limit ?? 40, 1), 100)
    var filter = StashPhotoGraphQL.pageFilter(
        page: max(c.page ?? 1, 1), size: limit, query: c.text, albums: albums
    )
    if let sort = c.sortBy, stashSortKeys.contains(sort) {
        filter["sort"] = sort
        filter["direction"] = c.sortDescending == true ? "DESC" : "ASC"
    }
    var variables: [String: Any] = ["filter": filter]
    if let gallery = c.parentID, !albums {
        variables["image_filter"] = ["galleries": StashPhotoGraphQL.galleryCriterion(ids: [gallery])]
    }
    if albums {
        let result = try await stashData(c, server: url, query: query, variables: variables,
                                         as: StashPhotoGraphQL.FindGalleriesResponse.self).findGalleries
        return ["count": result.count, "items": result.galleries.map { gallery -> [String: Any] in
            ["id": gallery.id, "title": gallery.displayName, "thumbnail": gallery.cover?.paths?.thumbnail ?? "",
             "count": gallery.image_count ?? 0]
        }]
    }
    let result = try await stashData(c, server: url, query: query, variables: variables,
                                     as: StashPhotoGraphQL.FindImagesResponse.self).findImages
    return ["count": result.count, "items": result.images.map { image -> [String: Any] in
        ["id": image.id, "title": image.title ?? "", "image": image.paths.image ?? "",
         "thumbnail": image.paths.thumbnail ?? image.paths.image ?? "",
         "width": image.files?.first?.width ?? 0, "height": image.files?.first?.height ?? 0,
         "date": image.date ?? image.created_at ?? ""]
    }]
}

private let stashSortKeys: Set<String> = ["created_at", "date", "title", "rating", "filesize", "random",
                                          "updated_at", "images_count"]

private struct StashVersion: Decodable {
    struct Version: Decodable { let version: String? }
    let version: Version
}

private func stashData<Value: Decodable>(_ c: Command, server url: URL, query: String,
                                         variables: [String: Any]?, as type: Value.Type) async throws -> Value {
    var request = try StashPhotoGraphQL.request(server: url, apiKey: c.stashKey, query: query, variables: variables)
    request.timeoutInterval = 20
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
    guard (200..<300).contains(status) else { throw CoreFailure.stashHTTP(status) }
    return try JSONDecoder().decode(StashResponse<Value>.self, from: data).data
}

private func jellyfin(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    switch c.operation {
    case "login":
        let body = try JSONSerialization.data(withJSONObject: ["Username": c.username ?? "", "Pw": c.password ?? ""])
        let data = try await client.data("Users/AuthenticateByName", method: "POST", body: body)
        let result = try JSONDecoder().decode(AuthResult.self, from: data)
        guard !result.AccessToken.isEmpty else { throw CoreFailure.invalidCommand }
        return ["userID": try requireID(result.User.Id), "accessToken": result.AccessToken,
                "userName": result.User.Name ?? "", "serverID": result.ServerId ?? ""]
    case "browse":
        let user = try requireID(c.userID)
        let sort = c.sortBy.flatMap { sortKeys.contains($0) ? $0 : nil } ?? "SortName"
        var query = [URLQueryItem(name: "Recursive", value: (c.recursive ?? true) ? "true" : "false"),
                     URLQueryItem(name: "Fields", value: itemFields),
                     URLQueryItem(name: "SortBy", value: sort)] + pageQuery(c)
        if c.sortDescending == true { query.append(URLQueryItem(name: "SortOrder", value: "Descending")) }
        let types = (c.itemTypes ?? c.itemType.map { [$0] } ?? []).filter { browsableTypes.contains($0) }
        if !types.isEmpty { query.append(URLQueryItem(name: "IncludeItemTypes", value: types.joined(separator: ","))) }
        if let parent = c.parentID { query.append(URLQueryItem(name: "ParentId", value: try requireID(parent))) }
        if let term = c.text?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty {
            query.append(URLQueryItem(name: "searchTerm", value: term))
        }
        let page = try JSONDecoder().decode(Page.self, from: await client.data("Users/\(user)/Items", query: query))
        return pageJSON(page, start: max(0, c.startIndex ?? 0))
    case "item":
        let user = try requireID(c.userID), itemID = try requireID(c.itemID)
        let item = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(itemID)"))
        return ["item": itemJSON(item)]
    case "seasons":
        let user = try requireID(c.userID), series = try requireID(c.seriesID)
        let page = try JSONDecoder().decode(Page.self, from: await client.data("Shows/\(series)/Seasons", query: [
            URLQueryItem(name: "userId", value: user), URLQueryItem(name: "Fields", value: "Overview,ImageTags,ChildCount"),
        ]))
        return ["items": page.Items.map(itemJSON)]
    case "episodes":
        let user = try requireID(c.userID), series = try requireID(c.seriesID)
        var query = [URLQueryItem(name: "userId", value: user), URLQueryItem(name: "Fields", value: itemFields)] + pageQuery(c)
        if let season = c.seasonID { query.append(URLQueryItem(name: "seasonId", value: try requireID(season))) }
        let page = try JSONDecoder().decode(Page.self, from: await client.data("Shows/\(series)/Episodes", query: query))
        return pageJSON(page, start: max(0, c.startIndex ?? 0))
    case "similar":
        // "More Like This" beside a title or a series.
        let user = try requireID(c.userID), itemID = try requireID(c.itemID)
        let page = try JSONDecoder().decode(Page.self, from: await client.data("Items/\(itemID)/Similar", query: [
            URLQueryItem(name: "userId", value: user), URLQueryItem(name: "Fields", value: itemFields),
            URLQueryItem(name: "Limit", value: String(min(100, max(1, c.limit ?? 16)))),
        ]))
        return ["items": page.Items.map(itemJSON)]
    case "nextUp":
        // The episode a series continues with, if it has one.
        let user = try requireID(c.userID), series = try requireID(c.seriesID)
        let page = try JSONDecoder().decode(Page.self, from: await client.data("Shows/NextUp", query: [
            URLQueryItem(name: "userId", value: user), URLQueryItem(name: "seriesId", value: series),
            URLQueryItem(name: "Fields", value: itemFields), URLQueryItem(name: "Limit", value: "1"),
        ]))
        return ["items": page.Items.map(itemJSON)]
    case "home":
        return try await home(user: try requireID(c.userID), client: client)
    case "state":
        let user = try requireID(c.userID), item = try requireID(c.itemID)
        if let favorite = c.favorite {
            _ = try await client.data("Users/\(user)/FavoriteItems/\(item)", method: favorite ? "POST" : "DELETE")
        }
        if let played = c.played {
            _ = try await client.data("Users/\(user)/PlayedItems/\(item)", method: played ? "POST" : "DELETE")
        }
        return ["ok": true]
    case "offlineProgress":
        return try await offlineProgress(c, client: client)
    case "download":
        let user = try requireID(c.userID), itemID = try requireID(c.itemID)
        let item = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(itemID)"))
        guard item.CanDownload == true else { throw CoreFailure.downloadsForbidden }
        let container = item.MediaSources?.first?.Container?.lowercased().filter { $0.isLetter || $0.isNumber } ?? "mkv"
        return ["url": client.request("Items/\(itemID)/Download").url!.absoluteString,
                "fileName": "\(itemID).\(container)", "itemID": itemID]
    case "segments":
        return try await segments(c, client: client)
    case "playback":
        return try await playback(c, client: client)
    case "mediaInfo":
        return try await mediaInfo(c, client: client)
    case "transcodingInfo":
        return try await transcodingInfo(c, client: client)
    case "stopEncoding":
        // Ends a transcode a newer stream replaced.
        let session = try requireID(c.playSessionID)
        guard let device = deviceID(in: c) else { throw CoreFailure.invalidCommand }
        _ = try await client.data("Videos/ActiveEncodings", query: [
            URLQueryItem(name: "deviceId", value: device), URLQueryItem(name: "playSessionId", value: session),
        ], method: "DELETE")
        return ["ok": true]
    case "subtitles":
        return try subtitleJSON(try await subtitleText(c, client: client))
    case "subtitleFile":
        // The track as the server converts it, to keep beside a download.
        let text = try await subtitleText(c, client: client)
        _ = try RAVESubtitleTrack(text: text)
        return ["text": text]
    case "started", "progress", "stopped":
        _ = await StallDecisions.shared.update(c)
        let item = try requireID(c.itemID)
        let position = c.position ?? 0
        guard position.isFinite, position >= 0, position < 1e9 else { throw CoreFailure.invalidCommand }
        let method = c.playMethod.flatMap { ["Transcode", "DirectStream", "DirectPlay"].contains($0) ? $0 : nil }
        let body: [String: Any] = ["ItemId": item, "MediaSourceId": c.sourceID ?? item,
                                   "PlaySessionId": c.playSessionID ?? "", "PositionTicks": Int64(position * 10_000_000),
                                   "IsPaused": c.paused ?? false, "CanSeek": true, "PlayMethod": method ?? "DirectPlay"]
        let path = c.operation == "started" ? "Sessions/Playing" : c.operation == "stopped" ? "Sessions/Playing/Stopped" : "Sessions/Playing/Progress"
        _ = try await client.data(path, method: "POST", body: JSONSerialization.data(withJSONObject: body))
        return ["ok": true]
    default: throw CoreFailure.invalidCommand
    }
}

/// The Home rows. A row that fails is left out; the whole page fails only when
/// the sign-in is refused or nothing loads.
private func home(user: String, client: JellyfinHTTP) async throws -> [String: Any] {
    func row(_ path: String, _ query: [URLQueryItem]) async -> Result<[Item], Error> {
        do { return .success(try JSONDecoder().decode(Page.self, from: await client.data(path, query: query)).Items) }
        catch { return .failure(error) }
    }
    func query(_ pairs: [(String, String)]) -> [URLQueryItem] { pairs.map { URLQueryItem(name: $0.0, value: $0.1) } }
    async let resumeRow = row("Users/\(user)/Items/Resume", query([("MediaTypes", "Video"), ("Recursive", "true"), ("Limit", "16")]))
    async let nextRow = row("Shows/NextUp", query([("userId", user), ("Limit", "20")]))
    async let watchedRow = row("Users/\(user)/Items", query([("IncludeItemTypes", "Episode"), ("Recursive", "true"), ("Filters", "IsPlayed"), ("SortBy", "DatePlayed"), ("SortOrder", "Descending"), ("Limit", "60")]))
    async let moviesRow = row("Users/\(user)/Items", query([("IncludeItemTypes", "Movie"), ("Recursive", "true"), ("SortBy", "DateCreated"), ("SortOrder", "Descending"), ("Limit", "16")]))
    async let showsRow = row("Users/\(user)/Items", query([("IncludeItemTypes", "Series"), ("Recursive", "true"), ("SortBy", "DateCreated"), ("SortOrder", "Descending"), ("Limit", "16")]))
    let results = await (resume: resumeRow, next: nextRow, watched: watchedRow, movies: moviesRow, shows: showsRow)
    let shown = [results.resume, results.next, results.movies, results.shows]
    let failures = shown.compactMap { result -> Error? in
        if case .failure(let error) = result { return error }
        return nil
    }
    for failure in failures {
        if case JellyfinHTTP.Failure.http(401) = failure { throw failure }
    }
    if failures.count == shown.count, let first = failures.first { throw first }
    try Task.checkCancellation()
    let resume = (try? results.resume.get()) ?? []
    let next = (try? results.next.get()) ?? []
    let watched = (try? results.watched.get()) ?? []
    let movies = (try? results.movies.get()) ?? []
    let shows = (try? results.shows.get()) ?? []
    func shelf(_ id: String, _ title: String, _ items: [Item]) -> [String: Any] {
        ["id": id, "title": title, "items": items.map(itemJSON)]
    }
    var shelves = [[String: Any]]()
    if !resume.isEmpty { shelves.append(shelf("continue", "Continue Watching", resume)) }
    func orderingEntry(_ item: Item, resume: Bool) -> LibraryUpNextEntry {
        LibraryUpNextEntry(id: item.Id, seriesID: item.SeriesId,
                           lastPlayedAt: jellyfinDate(item.UserData?.LastPlayedDate), isResume: resume)
    }
    let orderedIDs = LibraryUpNextOrdering.orderedIDs(
        resume: resume.map { orderingEntry($0, resume: true) },
        nextUp: next.map { orderingEntry($0, resume: false) },
        watchedEpisodes: watched.map { orderingEntry($0, resume: false) })
    // Continue Watching already shows what is partly watched: Up Next is the
    // rest. A show whose resume point is the newer one isn't repeated there.
    let resumeIDs = Set(resume.map(\.Id))
    let nextByID = Dictionary(next.map { ($0.Id, $0) }, uniquingKeysWith: { first, _ in first })
    let orderedNext = orderedIDs.filter { !resumeIDs.contains($0) }.compactMap { nextByID[$0] }
    if !orderedNext.isEmpty { shelves.append(shelf("up-next", "Up Next", orderedNext)) }
    if !movies.isEmpty { shelves.append(shelf("recent-movies", "Recently Added Movies", movies)) }
    if !shows.isEmpty { shelves.append(shelf("recent-shows", "Recently Added Shows", shows)) }
    return ["featured": (movies + shows).filter { $0.ImageTags?["Primary"] != nil }.prefix(6).map(itemJSON),
            "shelves": shelves, "incomplete": !failures.isEmpty]
}

/// Sends a position recorded while offline. A title watched on another device
/// since then keeps the newer position; finishing it here still counts.
private func offlineProgress(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    let user = try requireID(c.userID), item = try requireID(c.itemID)
    let position = c.position ?? 0
    guard position.isFinite, position >= 0, position < 1e9 else { throw CoreFailure.invalidCommand }
    let played = c.played ?? false
    let watchedAt = c.watchedAt.map(Date.init(timeIntervalSince1970:))
    if let watchedAt {
        let current = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(item)"))
        if let latest = jellyfinDate(current.UserData?.LastPlayedDate), latest.timeIntervalSince(watchedAt) > 60 {
            if played, current.UserData?.Played != true {
                _ = try await client.data("Users/\(user)/PlayedItems/\(item)", method: "POST")
            }
            return ["ok": true, "applied": false]
        }
    }
    // `Played` is only ever set, never cleared: watching part of a title again
    // does not make it unwatched.
    var body: [String: Any] = ["PlaybackPositionTicks": Int64(position * 10_000_000),
                               "LastPlayedDate": ISO8601DateFormatter().string(from: watchedAt ?? Date())]
    if played { body["Played"] = true }
    let data = try JSONSerialization.data(withJSONObject: body)
    do {
        _ = try await client.data("UserItems/\(item)/UserData", query: [URLQueryItem(name: "userId", value: user)],
                                  method: "POST", body: data)
    } catch JellyfinHTTP.Failure.http(404) {
        _ = try await client.data("Users/\(user)/Items/\(item)/UserData", query: [URLQueryItem(name: "userId", value: user)],
                                  method: "POST", body: data)
    }
    return ["ok": true, "applied": true]
}

private func segments(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    let user = try requireID(c.userID), itemID = try requireID(c.itemID)
    let page = try? JSONDecoder().decode(SegmentPage.self, from: await client.data("MediaSegments/\(itemID)"))
    let served = page?.Items ?? []
    var segments = served.compactMap { segment -> LibraryMediaSegment? in
        guard let kind = LibraryMediaSegment.Kind.serverType(segment.Type),
              let start = segment.StartTicks, let end = segment.EndTicks, end > start else { return nil }
        return LibraryMediaSegment(kind: kind, startSeconds: Double(start) / 10_000_000,
                                   endSeconds: Double(end) / 10_000_000)
    }
    if segments.isEmpty {
        let item = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(itemID)"))
        segments = LibrarySegmentSkipPolicy.chapterSegments(
            (item.Chapters ?? []).map { ($0.Name, $0.StartPositionTicks) },
            runtimeTicks: item.RunTimeTicks
        )
    }
    segments.sort { $0.startSeconds < $1.startSeconds }
    return ["segments": segments.map { segment in
        ["kind": segment.kind.rawValue, "startSeconds": segment.startSeconds,
         "endSeconds": segment.endSeconds] as [String: Any]
    }]
}

private func description(of source: Source) -> MediaDescription {
    let streams = source.MediaStreams ?? []
    let picture = streams.first { $0.Type == "Video" }
    return MediaDescription(
        container: source.Container ?? "",
        bitrate: source.Bitrate,
        video: picture.map {
            .init(codec: $0.Codec ?? "", width: $0.Width ?? 0, height: $0.Height ?? 0, bitDepth: $0.BitDepth,
                  pixelFormat: $0.PixelFormat, rangeType: $0.VideoRangeType ?? "SDR", bitrate: $0.BitRate,
                  frameRate: $0.RealFrameRate ?? $0.AverageFrameRate ?? 0)
        },
        audio: streams.filter { $0.Type == "Audio" }.compactMap { track in
            guard let index = track.Index else { return nil }
            return .init(index: index, codec: track.Codec ?? "", profile: track.Profile, channels: track.Channels ?? 2,
                         language: track.Language ?? "", name: track.DisplayTitle ?? track.Title ?? track.Language ?? "Audio",
                         isDefault: track.IsDefault ?? false, isExternal: track.IsExternal ?? false,
                         spatialFormat: track.AudioSpatialFormat == "None" ? nil : track.AudioSpatialFormat,
                         bitrate: track.BitRate, sampleRate: track.SampleRate, bitDepth: track.BitDepth)
        },
        subtitles: streams.filter { $0.Type == "Subtitle" }.compactMap { track in
            track.Index.map { .init(index: $0, codec: track.Codec ?? "") }
        })
}

private func audioTracksJSON(_ media: MediaDescription, streams: [Stream]?,
                             capabilities: DeviceCapabilities?) -> [[String: Any]] {
    let embedded = media.audio.filter { !$0.isExternal }
    return media.audio.map { track in
        var value: [String: Any] = [
            "index": track.index, "name": track.name, "language": track.language, "codec": track.codec,
            "profile": track.profile ?? "", "channels": track.channels, "default": track.isDefault,
            // Whether the device can decode it from the file as it is.
            "supported": !track.isExternal && PlaybackPlanner.audioProblem(track, capabilities) == nil,
        ]
        if let ordinal = embedded.firstIndex(where: { $0.index == track.index }) { value["ordinal"] = ordinal }
        if let spatial = track.spatialFormat { value["spatialFormat"] = spatial }
        if let stream = streams?.first(where: { $0.Index == track.index }) {
            // The file's own name for the track ("Commentary"), apart from the server's composed one.
            if let title = stream.Title { value["title"] = title }
            if let layout = stream.ChannelLayout { value["layout"] = layout }
            if let rate = stream.SampleRate { value["sampleRate"] = rate }
            if let rate = stream.BitRate { value["bitrate"] = rate }
        }
        return value
    }
}

private func subtitleTracksJSON(_ source: Source) -> [[String: Any]] {
    (source.MediaStreams ?? []).filter { $0.Type == "Subtitle" }.map { track in
        let kind = MediaDescription.Subtitle(index: track.Index ?? -1, codec: track.Codec ?? "")
        return ["index": kind.index, "name": track.DisplayTitle ?? track.Language ?? "Subtitle",
                "codec": kind.codec,
                // Text is drawn by the player; pictures have to be burned into the video.
                "playable": kind.isText, "burnIn": kind.isImage,
                "forced": track.IsForced ?? false, "language": track.Language ?? "", "title": track.Title ?? ""]
    }
}

private func chaptersJSON(_ item: Item) -> [[String: Any]] {
    (item.Chapters ?? []).map { ["title": $0.Name ?? "", "start": seconds($0.StartPositionTicks)] }
}

private func videoFactsJSON(_ stream: Stream, stereo: String) -> [String: Any] {
    var value: [String: Any] = [
        "codec": stream.Codec ?? "", "profile": stream.Profile ?? "", "width": stream.Width ?? 0,
        "height": stream.Height ?? 0, "bitDepth": stream.BitDepth ?? 8,
        "frameRate": stream.RealFrameRate ?? stream.AverageFrameRate ?? 0,
        "range": stream.VideoRangeType ?? "SDR", "pixelFormat": stream.PixelFormat ?? "",
        "bitrate": stream.BitRate ?? 0, "stereo": stereo,
    ]
    if let profile = stream.DvProfile { value["dolbyVisionProfile"] = profile }
    return value
}

private func spatialStreamingJSON() -> [String: Any] {
    ["method": PlaybackMethod.videoTranscode.rawValue,
     "reasons": [ConversionReason.spatialVideo.rawValue], "notes": [String]()]
}

/// What a title is and how it would reach this device, at every quality,
/// without starting a stream.
private func mediaInfo(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    let user = try requireID(c.userID), itemID = try requireID(c.itemID)
    let item = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(itemID)"))
    guard let source = item.MediaSources?.first else { throw CoreFailure.noSource }
    let media = description(of: source)
    let video = source.MediaStreams?.first { $0.Type == "Video" }
    let choice = PlaybackChoice(quality: c.quality ?? .auto, audioIndex: c.audioIndex,
                                audioLanguage: c.audioLanguage ?? "",
                                audioPreference: c.audioPreference ?? .automatic, linkBitrate: c.linkBitrate,
                                subtitleIndex: c.subtitleIndex)
    let decision = PlaybackPlanner.decide(media, capabilities: c.capabilities, choice: choice)
    let spatial = c.flat == true ? nil : await spatialStream(client, itemID: itemID, source: source, video: video)
    var reply: [String: Any] = [
        "itemID": itemID, "sourceID": source.Id, "container": source.Container ?? "",
        "bitrate": source.Bitrate ?? 0, "sizeBytes": source.Size ?? 0,
        "runtimeSeconds": seconds(item.RunTimeTicks), "spatialVideo": spatial != nil,
        "audioTracks": audioTracksJSON(media, streams: source.MediaStreams, capabilities: c.capabilities),
        "subtitles": subtitleTracksJSON(source), "chapters": chaptersJSON(item),
        "streaming": spatial != nil ? spatialStreamingJSON() : streamingJSON(decision, media: media),
        "levels": levelsJSON(media, capabilities: c.capabilities, choice: choice),
        "audioFormats": audioFormatsJSON(media, capabilities: c.capabilities, choice: choice),
        "audioFormat": choice.audioPreference.rawValue,
    ]
    if let video { reply["video"] = videoFactsJSON(video, stereo: item.Video3DFormat ?? "Mono") }
    if let audio = decision.audio { reply["audioIndex"] = audio.index }
    return reply
}

/// The server's own account of the stream this device is being sent.
private func transcodingInfo(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    guard let device = deviceID(in: c) else { throw CoreFailure.invalidCommand }
    let sessions = try JSONDecoder().decode([ServerSession].self, from: await client.data(
        "Sessions", query: [URLQueryItem(name: "deviceId", value: device)]))
    guard let info = sessions.compactMap(\.TranscodingInfo).first else { return ["transcoding": NSNull()] }
    return ["transcoding": [
        "videoDirect": info.IsVideoDirect ?? false, "audioDirect": info.IsAudioDirect ?? false,
        "videoCodec": info.VideoCodec ?? "", "audioCodec": info.AudioCodec ?? "",
        "audioChannels": info.AudioChannels ?? 0, "bitrate": info.Bitrate ?? 0,
        "width": info.Width ?? 0, "height": info.Height ?? 0,
        "hardware": info.HardwareAccelerationType ?? "", "reasons": info.TranscodeReasons ?? [],
    ] as [String: Any]]
}

/// What is being played and what is being converted, for the player to show.
private func streamingJSON(_ decision: PlaybackDecision, media: MediaDescription) -> [String: Any] {
    var value: [String: Any] = [
        "method": decision.method.rawValue,
        "reasons": decision.reasons.map(\.rawValue),
        "notes": decision.notes.map(\.rawValue),
    ]
    if let video = media.video {
        var picture: [String: Any] = ["codec": video.codec, "width": video.width, "height": video.height,
                                      "bitDepth": video.bitDepth ?? 8, "range": video.rangeType,
                                      "converted": decision.videoTarget != nil]
        if let target = decision.videoTarget {
            picture["targetCodec"] = target.codec
            // What should arrive, and what a server without HEVC would send.
            picture["targetWidth"] = target.width
            picture["targetHeight"] = target.height
            picture["targetBitrate"] = target.bitrate
            if let width = target.h264Width, let height = target.h264Height {
                picture["fallbackWidth"] = width
                picture["fallbackHeight"] = height
            }
        }
        value["video"] = picture
    }
    if let sound = soundJSON(decision) { value["audio"] = sound }
    if let reason = decision.preferenceReason { value["audioFormatReason"] = reason.rawValue }
    if let index = decision.burnSubtitleIndex { value["subtitleBurnIn"] = index }
    if let index = decision.substitutedAudio { value["substitutedAudio"] = index }
    return value
}

private func soundJSON(_ decision: PlaybackDecision) -> [String: Any]? {
    guard let audio = decision.audio else { return nil }
    var sound: [String: Any] = ["index": audio.index, "codec": audio.codec, "profile": audio.profile ?? "",
                                "channels": audio.channels, "converted": decision.audioTarget != nil]
    if let target = decision.audioTarget {
        sound["targetCodec"] = target.codec
        sound["targetChannels"] = target.channels
    }
    if let bitrate = decision.audioBitrate { sound["bitrate"] = bitrate }
    return sound
}

/// Each way the sound can be asked for, whether this title and device can do
/// it, and what it would send. A poor link is the plan's to say, not this.
private func audioFormatsJSON(_ media: MediaDescription, capabilities: DeviceCapabilities?,
                              choice: PlaybackChoice) -> [[String: Any]] {
    var choice = choice
    choice.quality = .original
    choice.linkBitrate = nil
    return LibraryAudioPreference.allCases.map { preference in
        choice.audioPreference = preference
        let decision = PlaybackPlanner.decide(media, capabilities: capabilities, choice: choice)
        var value: [String: Any] = ["format": preference.rawValue]
        if let reason = decision.preferenceReason { value["reason"] = reason.rawValue }
        if let sound = soundJSON(decision) { value["audio"] = sound }
        return value
    }
}

/// What each quality level would do with this title, so a player can say what
/// choosing or falling to one costs before it happens.
private func levelsJSON(_ media: MediaDescription, capabilities: DeviceCapabilities?,
                        choice: PlaybackChoice) -> [[String: Any]] {
    var choice = choice
    return LibraryStreamQuality.allCases.map { quality in
        choice.quality = quality
        var value = streamingJSON(PlaybackPlanner.decide(media, capabilities: capabilities, choice: choice), media: media)
        value["quality"] = quality.rawValue
        return value
    }
}

/// A plan for one server stream: its URL, its own play session id, and what the
/// player needs to know about it.
private func playback(_ c: Command, client: JellyfinHTTP) async throws -> [String: Any] {
    let user = try requireID(c.userID), itemID = try requireID(c.itemID)
    let item = try JSONDecoder().decode(Item.self, from: await client.data("Users/\(user)/Items/\(itemID)"))
    guard let source = item.MediaSources?.first else { throw CoreFailure.noSource }
    let media = description(of: source)
    let video = source.MediaStreams?.first { $0.Type == "Video" }
    let quality = c.quality ?? .auto
    let session = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var query = [URLQueryItem(name: "MediaSourceId", value: source.Id),
                 URLQueryItem(name: "PlaySessionId", value: session)]
    if let device = deviceID(in: c) { query.append(URLQueryItem(name: "DeviceId", value: device)) }
    // A watched title starts over: Jellyfin keeps the last position on one it has marked played.
    let resume = item.UserData?.Played == true ? 0 : seconds(item.UserData?.PlaybackPositionTicks)
    var plan: [String: Any] = [
        "authorization": c.authorization ?? "", "name": item.Name ?? "Untitled", "sourceID": source.Id,
        "playSessionID": session, "quality": quality.rawValue, "position": c.position ?? resume,
        "runtimeSeconds": seconds(item.RunTimeTicks),
        "audioTracks": audioTracksJSON(media, streams: source.MediaStreams, capabilities: c.capabilities),
        "chapters": chaptersJSON(item),
    ]
    // A spatial video (MV-HEVC, from a Vision Pro or iPhone) decodes here
    // as its left eye only. The plugin streams it side by side instead,
    // converting as it plays; whatever quality was asked for, that
    // stream is the only 3D one.
    if c.flat != true, let spatial = await spatialStream(client, itemID: itemID, source: source, video: video) {
        plan["url"] = client.request(spatial.playlist!).url!.absoluteString
        plan["width"] = spatial.width ?? 3840
        plan["height"] = spatial.height ?? 1920
        plan["codec"] = "hevc"
        plan["bitrate"] = spatial.bitsPerSecond ?? source.Bitrate ?? 0
        plan["stereo"] = spatial.video3DFormat ?? "FullSideBySide"
        plan["subtitles"] = [[String: Any]]()
        plan["spatialVideo"] = true
        plan["playMethod"] = "Transcode"
        plan["transcoding"] = true
        plan["streaming"] = spatialStreamingJSON()
        return plan
    }
    let choice = PlaybackChoice(quality: quality, audioIndex: c.audioIndex, audioLanguage: c.audioLanguage ?? "",
                                audioPreference: c.audioPreference ?? .automatic, linkBitrate: c.linkBitrate,
                                subtitleIndex: c.subtitleIndex, forceRemux: c.forceRemux ?? false,
                                forceAudioConversion: c.forceAudioConversion ?? false,
                                forceVideoConversion: c.forceVideoConversion ?? false)
    let decision = PlaybackPlanner.decide(media, capabilities: c.capabilities, choice: choice)
    let direct = decision.method == .directPlay
    let path: String
    if direct {
        path = "Videos/\(itemID)/stream"
        query.append(URLQueryItem(name: "static", value: "true"))
    } else {
        path = "Videos/\(itemID)/master.m3u8"
        query += PlaybackPlanner.query(decision, media: media)
    }
    plan["url"] = client.request(path, query: query).url!.absoluteString
    plan["width"] = video?.Width ?? 1920
    plan["height"] = video?.Height ?? 1080
    plan["codec"] = video?.Codec ?? "unknown"
    plan["bitrate"] = source.Bitrate ?? 0
    // A quality level is a video bitrate, so falling from one starts at the video's.
    plan["videoBitrate"] = video?.BitRate ?? source.Bitrate ?? 0
    plan["audioFormats"] = audioFormatsJSON(media, capabilities: c.capabilities, choice: choice)
    plan["audioFormat"] = choice.audioPreference.rawValue
    plan["stereo"] = item.Video3DFormat ?? "Mono"
    plan["subtitles"] = subtitleTracksJSON(source)
    plan["playMethod"] = direct ? "DirectPlay" : decision.method == .remux ? "DirectStream" : "Transcode"
    plan["transcoding"] = !direct
    plan["streaming"] = streamingJSON(decision, media: media)
    plan["levels"] = levelsJSON(media, capabilities: c.capabilities, choice: choice)
    if let audio = decision.audio { plan["audioIndex"] = audio.index }
    if let ordinal = decision.audioOrdinal { plan["audioOrdinal"] = ordinal }
    return plan
}

/// The plugin's side-by-side stream of a spatial video, when this is one and
/// the server has the plugin. Only HEVC in MOV/MP4 is asked about, and any
/// failure (no plugin, not spatial, a server that can't decode MV-HEVC) means
/// the item plays as it is.
private func spatialStream(_ client: JellyfinHTTP, itemID: String, source: Source, video: Stream?) async -> SpatialStream? {
    let containers = Set((source.Container ?? "").lowercased().split(separator: ",").map(String.init))
    guard video?.Codec?.lowercased() == "hevc", !containers.isDisjoint(with: ["mov", "mp4", "m4v"]),
          let data = try? await client.data("Spatial/\(itemID)", timeout: 40),
          let spatial = try? JSONDecoder().decode(SpatialStream.self, from: data),
          spatial.spatial, spatial.playlist != nil else { return nil }
    return spatial
}

/// Extracting a track can take the server a while on a long file.
private func subtitleText(_ c: Command, client: JellyfinHTTP) async throws -> String {
    let item = try requireID(c.itemID), source = try requireID(c.sourceID)
    guard let index = c.trackIndex, index >= 0 else { throw CoreFailure.invalidCommand }
    let data = try await client.data("Videos/\(item)/\(source)/Subtitles/\(index)/Stream.vtt", timeout: 100)
    return String(decoding: data, as: UTF8.self)
}

private func subtitleJSON(_ text: String) throws -> [String: Any] {
    let track = try RAVESubtitleTrack(text: text)
    return ["cues": track.cues.map { cue in
        ["start": cue.start, "end": cue.end, "text": cue.plainText, "top": cue.placement == .top] as [String: Any]
    }]
}
