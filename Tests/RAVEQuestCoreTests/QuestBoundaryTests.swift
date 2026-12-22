import Foundation
import Testing
import RAVEMediaCore
@testable import RAVEQuestCore

/// The envelope, the deadline, the library operations and the stall rules.
/// An extension, so these share the serialized suite and its stub.
extension QuestPlaybackTests {
    static let device = "0c4f3d8e-1111-2222-3333-444455556666"
    static let authorization = "MediaBrowser Client=\"Convolution\", Device=\"Quest\", DeviceId=\"\(device)\", Version=\"0.2\", Token=\"t\""

    static func run(_ operation: String, _ extra: [String: Any] = [:]) async throws -> [String: Any] {
        var command: [String: Any] = ["operation": operation, "server": server, "authorization": authorization,
                                      "userID": user]
        command.merge(extra) { _, new in new }
        return try await call(command)
    }

    static func list(_ items: [String], total: Int? = nil) -> String {
        let count = total.map { ",\"TotalRecordCount\":\($0)" } ?? ""
        return "{\"Items\":[\(items.joined(separator: ","))]\(count)}"
    }

    // MARK: - Envelope

    @Test func everyReplyCarriesTheProtocolVersionAndEchoesTheRequest() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404))
        let replies = [
            try await Self.call(["operation": "health", "requestID": "a"]),
            try await Self.call(["operation": "parseSubtitles", "requestID": "b", "text": "WEBVTT\n\n00:01.000 --> 00:02.000\nHi"]),
            try await Self.call(["operation": "skip", "requestID": "c", "segments": [[String: Any]](), "currentTime": 1]),
            try await Self.call(["operation": "stall", "requestID": "d", "sessionKey": "envelope", "quality": "auto"]),
            try await Self.run("playback", ["requestID": "e", "itemID": Self.item]),
            try await Self.run("nonsense", ["requestID": "f"]),
        ]
        for (reply, id) in zip(replies, ["a", "b", "c", "d", "e", "f"]) {
            #expect(reply["protocolVersion"] as? Int == 1)
            #expect(reply["requestID"] as? String == id)
        }
        #expect(replies[2]["segment"] is NSNull)
        #expect(replies[4]["errorCode"] as? String == "http_404")
        #expect(replies[5]["errorCode"] as? String == "invalid_command")
    }

    @Test func aServerThatNeverAnswersEndsAsATimeout() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["GET /Users/\(Self.user)/Items": .hang])
        let started = Date()
        let reply = try await Self.run("browse", ["deadlineMillis": 300])
        #expect(reply["errorCode"] as? String == "timeout")
        #expect(reply["protocolVersion"] as? Int == 1)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func loginReturnsOnlyWhatTheAppKeeps() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [
            "POST /Users/AuthenticateByName": .json(#"{"User":{"Id":"u-1","Name":"Dev","Policy":{}},"AccessToken":"secret","ServerId":"s1","SessionInfo":{}}"#),
        ])
        let reply = try await Self.run("login", ["username": "dev", "password": "pw"])
        #expect(reply["userID"] as? String == "u-1")
        #expect(reply["accessToken"] as? String == "secret")
        #expect(reply["userName"] as? String == "Dev")
        #expect(reply["User"] == nil && reply["SessionInfo"] == nil)
        let body = try #require(StubJellyfin.requests.first).body
        #expect(body.contains(#""Username":"dev""#))

        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["POST /Users/AuthenticateByName": .status(401)])
        let refused = try await Self.run("login", ["username": "dev", "password": "wrong"])
        #expect(refused["errorCode"] as? String == "http_401")
    }

    // MARK: - Streams

    @Test func streamsUseTheInstallationsDeviceID() async throws {
        StubJellyfin.reset(item: Self.itemJSON(codec: "h264", container: "mkv"), spatial: .status(404))
        let plan = try await Self.run("playback", ["itemID": Self.item])
        let text = try #require(plan["url"] as? String)
        let url = try #require(URLComponents(string: text))
        #expect(url.queryItems?.first { $0.name == "DeviceId" }?.value == Self.device)
        #expect(plan["playMethod"] as? String == "DirectPlay")
        #expect(plan["transcoding"] as? Bool == false)
        #expect(plan["runtimeSeconds"] as? Double == 60)

        let capped = try await Self.run("playback", ["itemID": Self.item, "quality": "mbps10", "deviceID": "other-device"])
        let cappedText = try #require(capped["url"] as? String)
        let cappedURL = try #require(URLComponents(string: cappedText))
        #expect(cappedURL.queryItems?.first { $0.name == "DeviceId" }?.value == "other-device")
        #expect(capped["playMethod"] as? String == "Transcode")
        #expect(capped["playSessionID"] as? String != plan["playSessionID"] as? String)
    }

    @Test func aWatchedTitleStartsOver() async throws {
        let watched = Self.itemJSON(codec: "h264", container: "mkv", positionTicks: 300_000_000)
            .replacingOccurrences(of: #""Played":false"#, with: #""Played":true"#)
        StubJellyfin.reset(item: watched, spatial: .status(404))
        #expect(try await Self.playback()["position"] as? Double == 0)
    }

    @Test func stopEncodingEndsTheReplacedTranscode() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["DELETE /Videos/ActiveEncodings": .status(204)])
        let reply = try await Self.run("stopEncoding", ["playSessionID": "old123"])
        #expect(reply["ok"] as? Bool == true)
        let request = try #require(StubJellyfin.requests.first)
        #expect(request.method == "DELETE")
        #expect(request.query == ["deviceId": Self.device, "playSessionId": "old123"])

        let anonymous = try await Self.run("stopEncoding", ["playSessionID": "old123", "authorization": "MediaBrowser Token=\"t\""])
        #expect(anonymous["errorCode"] as? String == "invalid_command")
    }

    @Test func reportsNameTheStreamAndItsMethod() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: ["POST /Sessions/Playing/Progress": .status(204)])
        _ = try await Self.run("progress", ["itemID": Self.item, "playSessionID": "new456", "sessionKey": "k",
                                            "position": 12.5, "paused": true, "playMethod": "Transcode"])
        let request = try #require(StubJellyfin.requests.first)
        let body = try #require(JSONSerialization.jsonObject(with: Data(request.body.utf8)) as? [String: Any])
        #expect(body["PlaySessionId"] as? String == "new456")
        #expect(body["PositionTicks"] as? Int == 125_000_000)
        #expect(body["IsPaused"] as? Bool == true)
        #expect(body["PlayMethod"] as? String == "Transcode")
    }

    // MARK: - Library

    @Test func browseAsksForOneKindAtATime() async throws {
        let box = #"{"Id":"b1","Name":"Saga","Type":"BoxSet","ChildCount":2,"ImageTags":{"Primary":"tag1"}}"#
        StubJellyfin.reset(item: nil, spatial: .status(404),
                           routes: ["GET /Users/\(Self.user)/Items": .json(Self.list([box], total: 41))])
        let page = try await Self.run("browse", ["itemTypes": ["BoxSet", "Person"], "startIndex": 0, "limit": 40,
                                                 "sortBy": "DateCreated", "sortDescending": true])
        let entry = try #require((page["items"] as? [[String: Any]])?.first)
        #expect(entry["type"] as? String == "BoxSet")
        #expect(entry["childCount"] as? Int == 2)
        #expect(entry["imageTag"] as? String == "tag1")
        #expect(page["totalCount"] as? Int == 41)
        #expect(page["nextStartIndex"] as? Int == 1)
        var query = try #require(StubJellyfin.requests.first).query
        #expect(query["IncludeItemTypes"] == "BoxSet")
        #expect(query["SortBy"] == "DateCreated")
        #expect(query["SortOrder"] == "Descending")
        #expect(query["Recursive"] == "true")

        StubJellyfin.reset(item: nil, spatial: .status(404),
                           routes: ["GET /Users/\(Self.user)/Items": .json(Self.list([]))])
        _ = try await Self.run("browse", ["parentID": "b1", "recursive": false, "sortBy": "Random"])
        query = try #require(StubJellyfin.requests.first).query
        #expect(query["ParentId"] == "b1")
        #expect(query["Recursive"] == "false")
        #expect(query["SortBy"] == "SortName")
        #expect(query["IncludeItemTypes"] == nil)
    }

    @Test func seriesOpensIntoSeasonsAndEpisodes() async throws {
        let season = #"{"Id":"s1","Name":"Season 1","Type":"Season","IndexNumber":1,"SeriesId":"abc123","UserData":{"UnplayedItemCount":3}}"#
        let episode = #"{"Id":"e1","Name":"Cold Open","Type":"Episode","IndexNumber":2,"ParentIndexNumber":1,"SeasonId":"s1","SeriesName":"Show","SeriesPrimaryImageTag":"st"}"#
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [
            "GET /Shows/\(Self.item)/Seasons": .json(Self.list([season])),
            "GET /Shows/\(Self.item)/Episodes": .json(Self.list([episode], total: 1)),
            "GET /Shows/NextUp": .json(Self.list([episode])),
        ])
        let seasons = try await Self.run("seasons", ["seriesID": Self.item])
        let first = try #require((seasons["items"] as? [[String: Any]])?.first)
        #expect(first["season"] as? Int == 1)
        #expect(first["unplayedCount"] as? Int == 3)
        let episodes = try await Self.run("episodes", ["seriesID": Self.item, "seasonID": "s1"])
        let entry = try #require((episodes["items"] as? [[String: Any]])?.first)
        #expect(entry["episode"] as? Int == 2)
        #expect(entry["seriesImageTag"] as? String == "st")
        #expect(episodes["nextStartIndex"] is NSNull)
        #expect(StubJellyfin.requests.last?.query["seasonId"] == "s1")
        let next = try await Self.run("nextUp", ["seriesID": Self.item])
        #expect((next["items"] as? [[String: Any]])?.count == 1)
        #expect(StubJellyfin.requests.last?.query["seriesId"] == Self.item)
    }

    @Test func moreLikeThisAsksForTheTitle() async throws {
        let movie = #"{"Id":"m1","Name":"Other","Type":"Movie","ProductionYear":1999}"#
        StubJellyfin.reset(item: nil, spatial: .status(404),
                           routes: ["GET /Items/\(Self.item)/Similar": .json(Self.list([movie]))])
        let reply = try await Self.run("similar", ["itemID": Self.item])
        let entry = try #require((reply["items"] as? [[String: Any]])?.first)
        #expect(entry["id"] as? String == "m1")
        #expect(entry["year"] as? Int == 1999)
        let query = try #require(StubJellyfin.requests.last).query
        #expect(query["userId"] == Self.user)
        #expect(query["Limit"] == "16")
    }

    @Test func homeSurvivesAFailingRow() async throws {
        let movie = #"{"Id":"m1","Name":"Film","Type":"Movie"}"#
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [
            "GET /Users/\(Self.user)/Items/Resume": .status(500),
            "GET /Shows/NextUp": .json(Self.list([])),
            "GET /Users/\(Self.user)/Items": .json(Self.list([movie])),
        ])
        let home = try await Self.run("home")
        let shelves = try #require(home["shelves"] as? [[String: Any]])
        #expect(shelves.compactMap { $0["id"] as? String } == ["recent-movies", "recent-shows"])
        #expect(home["incomplete"] as? Bool == true)

        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [
            "GET /Users/\(Self.user)/Items/Resume": .status(401),
            "GET /Shows/NextUp": .json(Self.list([])),
            "GET /Users/\(Self.user)/Items": .json(Self.list([movie])),
        ])
        #expect(try await Self.run("home")["errorCode"] as? String == "http_401")
    }

    @Test func jellyfinDatesParse() {
        #expect(jellyfinDate("2026-12-22T13:30:04.8987514Z") == jellyfinDate("2026-12-22T13:30:04Z"))
        #expect(jellyfinDate("2026-12-22T13:30:04Z") != nil)
        #expect(jellyfinDate("") == nil)
        #expect(jellyfinDate(nil) == nil)
    }

    // MARK: - Offline

    static func progressRoutes(lastPlayed: String, played: Bool = false) -> [String: StubJellyfin.Reply] {
        ["GET /Users/\(user)/Items/\(item)": .json(#"{"Id":"abc123","UserData":{"Played":\#(played),"LastPlayedDate":"\#(lastPlayed)"}}"#),
         "POST /UserItems/\(item)/UserData": .status(200),
         "POST /Users/\(user)/PlayedItems/\(item)": .status(200)]
    }

    @Test func offlinePositionIsSentAndNeverUnwatches() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: Self.progressRoutes(lastPlayed: "2026-01-01T00:00:00.0000000Z"))
        let watched = 1_800_000_000.0
        let reply = try await Self.run("offlineProgress", ["itemID": Self.item, "position": 90, "played": false, "watchedAt": watched])
        #expect(reply["applied"] as? Bool == true)
        let write = try #require(StubJellyfin.requests.last)
        let body = try #require(JSONSerialization.jsonObject(with: Data(write.body.utf8)) as? [String: Any])
        #expect(body["PlaybackPositionTicks"] as? Int == 900_000_000)
        #expect(body["Played"] == nil)
        #expect(body["LastPlayedDate"] as? String == "2027-01-15T08:00:00Z")

        _ = try await Self.run("offlineProgress", ["itemID": Self.item, "position": 0, "played": true, "watchedAt": watched])
        let finished = try #require(StubJellyfin.requests.last)
        #expect(finished.body.contains(#""Played":true"#))
    }

    @Test func aNewerPositionOnTheServerWins() async throws {
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: Self.progressRoutes(lastPlayed: "2027-06-01T00:00:00.0000000Z"))
        let older = try await Self.run("offlineProgress", ["itemID": Self.item, "position": 90, "watchedAt": 1_800_000_000.0])
        #expect(older["applied"] as? Bool == false)
        #expect(StubJellyfin.requests.map(\.method) == ["GET"])

        // Finishing it here still counts.
        let finished = try await Self.run("offlineProgress", ["itemID": Self.item, "position": 0, "played": true,
                                                              "watchedAt": 1_800_000_000.0])
        #expect(finished["applied"] as? Bool == false)
        #expect(StubJellyfin.requests.last?.path == "/Users/\(Self.user)/PlayedItems/\(Self.item)")
    }

    @Test func subtitleFileReturnsTheTrackAsServed() async throws {
        let path = "GET /Videos/\(Self.item)/src1/Subtitles/2/Stream.vtt"
        StubJellyfin.reset(item: nil, spatial: .status(404),
                           routes: [path: .json("WEBVTT\n\n00:01.000 --> 00:02.000\nBonjour")])
        let reply = try await Self.run("subtitleFile", ["itemID": Self.item, "sourceID": "src1", "trackIndex": 2])
        let text = try #require(reply["text"] as? String)
        let parsed = try await Self.call(["operation": "parseSubtitles", "text": text])
        #expect((parsed["cues"] as? [[String: Any]])?.first?["text"] as? String == "Bonjour")

        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [path: .json("<html>error</html>")])
        let broken = try await Self.run("subtitleFile", ["itemID": Self.item, "sourceID": "src1", "trackIndex": 2])
        #expect(broken["errorCode"] != nil)
    }

    @Test func upNextDoesNotRepeatContinueWatching() async throws {
        func episode(_ id: String, _ series: String, _ played: String) -> String {
            #"{"Id":"\#(id)","Name":"\#(id)","Type":"Episode","SeriesId":"\#(series)","UserData":{"LastPlayedDate":"\#(played)"}}"#
        }
        StubJellyfin.reset(item: nil, spatial: .status(404), routes: [
            // A partly watched episode, which NextUp also returns, and one
            // left behind in a show that has since moved on.
            "GET /Users/\(Self.user)/Items/Resume": .json(Self.list([
                episode("a2", "a", "2026-12-20T00:00:00Z"), episode("b1", "b", "2026-01-01T00:00:00Z")])),
            "GET /Shows/NextUp": .json(Self.list([
                episode("a2", "a", "2026-12-20T00:00:00Z"), episode("b4", "b", "2026-12-21T00:00:00Z"),
                episode("c1", "c", "2026-12-01T00:00:00Z")])),
            // Show b was watched further after its resume point.
            "GET /Users/\(Self.user)/Items": .json(Self.list([episode("b3", "b", "2026-12-21T00:00:00Z")])),
        ])
        let home = try await Self.run("home")
        let shelves = try #require(home["shelves"] as? [[String: Any]])
        func ids(_ name: String) -> [String] {
            let shelf = shelves.first { $0["id"] as? String == name }
            return (shelf?["items"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        }
        #expect(ids("continue") == ["a2", "b1"])
        #expect(ids("up-next") == ["b4", "c1"])
    }

    @Test func thePlanSaysWhatEveryLevelWouldDo() async throws {
        StubJellyfin.reset(item: Self.filmItem, spatial: .status(404))
        let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.quest3))
        let plan = try await Self.playback(extra: ["capabilities": capabilities])
        let levels = try #require(plan["levels"] as? [[String: Any]])
        #expect(levels.compactMap { $0["quality"] as? String } == LibraryStreamQuality.allCases.map(\.rawValue))
        let low = try #require(levels.first { $0["quality"] as? String == "mbps4" })
        #expect((low["notes"] as? [String])?.contains("audio_lossy") == true)
        let high = try #require(levels.first { $0["quality"] as? String == "mbps20" })
        #expect((high["audio"] as? [String: Any])?["targetCodec"] as? String == "flac")
    }

    @Test func thePlanSaysWhichSoundCanBeAskedFor() async throws {
        StubJellyfin.reset(item: Self.filmItem, spatial: .status(404))
        let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.quest3))
        let plan = try await Self.playback(extra: ["capabilities": capabilities, "audioPreference": "object"])
        #expect(plan["audioFormat"] as? String == "object")
        #expect(plan["videoBitrate"] as? Int == 60_000_000)
        let formats = try #require(plan["audioFormats"] as? [[String: Any]])
        #expect(formats.compactMap { $0["format"] as? String }
            == LibraryAudioPreference.allCases.map(\.rawValue))
        #expect(formats.map { $0["reason"] as? String }
            == [nil, "no_object_renderer", nil, nil, nil])
        let streaming = try #require(plan["streaming"] as? [String: Any])
        #expect(streaming["audioFormatReason"] as? String == "no_object_renderer")
        #expect((streaming["notes"] as? [String])?.contains("audio_format_unavailable") == true)
        #expect((streaming["audio"] as? [String: Any])?["bitrate"] as? Int != nil)
    }

    // MARK: - Stall rules across a quality step

    @Test func theMeasuredLinkSkipsLevelsItCannotCarry() async throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        func next(_ quality: String, link: Int, sound: Int) async throws -> LibraryStreamQuality? {
            let decisions = StallDecisions()
            let base: [String: Any] = ["sessionKey": "player", "playSessionID": "a", "quality": quality,
                                       "linkBitrate": link, "audioBitrate": sound, "waiting": true]
            _ = await decisions.update(try Self.stallCommand("started", base), now: start)
            _ = await decisions.update(try Self.stallCommand("stall", base), now: start.addingTimeInterval(20))
            return await decisions.update(try Self.stallCommand("stall", base), now: start.addingTimeInterval(27))
        }
        // 6 Mbps carries 4 of picture beside 0.8 of sound, not 10.
        #expect(try await next("auto", link: 6_000_000, sound: 4_500_000) == .mbps4)
        #expect(try await next("mbps20", link: 30_000_000, sound: 4_500_000) == .mbps10)
        // At the bottom only the sound is left to give.
        #expect(try await next("mbps1_5", link: 2_000_000, sound: 4_500_000) == .mbps1_5)
        #expect(try await next("mbps1_5", link: 1_000_000, sound: 192_000) == nil)
    }

    static func stallCommand(_ operation: String, _ extra: [String: Any]) throws -> Command {
        var value: [String: Any] = ["operation": operation, "quality": "auto", "sourceBitrate": 60_000_000, "hasFrame": true]
        value.merge(extra) { _, new in new }
        return try JSONDecoder().decode(Command.self, from: JSONSerialization.data(withJSONObject: value))
    }

    @Test func theSettleTimeHoldsAcrossTheNewStream() async throws {
        let decisions = StallDecisions()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func step(_ second: Double, _ operation: String, _ stream: String, _ extra: [String: Any] = [:]) async throws -> LibraryStreamQuality? {
            var value = extra
            value["sessionKey"] = "player"
            value["playSessionID"] = stream
            return await decisions.update(try Self.stallCommand(operation, value), now: start.addingTimeInterval(second))
        }
        _ = try await step(0, "started", "a")
        #expect(try await step(1, "stall", "a", ["waiting": true]) == nil)
        // A progress report in the middle of a stall does not end it.
        #expect(try await step(4, "progress", "a") == nil)
        #expect(try await step(8, "stall", "a", ["waiting": true]) == .mbps40)
        _ = try await step(9, "seekGrace", "b")
        #expect(try await step(14, "stall", "b", ["waiting": true]) == nil)
        #expect(try await step(22, "stall", "b", ["waiting": true]) == nil)
        #expect(try await step(24, "stall", "b", ["waiting": true]) != nil)
    }

    @Test func theFirstBufferIsNotAStall() async throws {
        let decisions = StallDecisions()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func step(_ second: Double, _ operation: String, started: Bool = false,
                  waiting: Bool = true) async throws -> LibraryStreamQuality? {
            var value: [String: Any] = ["sessionKey": "player", "playSessionID": "a", "transcoding": true]
            if operation == "stall" { value.merge(["started": started, "waiting": waiting, "hasFrame": true]) { _, new in new } }
            return await decisions.update(try Self.stallCommand(operation, value), now: start.addingTimeInterval(second))
        }
        _ = try await step(0, "started")
        // A frame may show while the buffer still fills: a server's encoder
        // starting up is far longer than a rebuffer.
        for second in stride(from: 1.0, to: 80, by: 1) { #expect(try await step(second, "stall") == nil) }
        // Once it has played, a long wait counts again, from there on.
        #expect(try await step(80, "stall", started: true, waiting: false) == nil)
        #expect(try await step(90, "stall", started: true) == nil)
        #expect(try await step(95, "stall", started: true) == nil)
        #expect(try await step(97, "stall", started: true) != nil)
    }

    @Test func loadingAgainGetsItsOwnAllowance() async throws {
        let decisions = StallDecisions()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func step(_ second: Double, started: Bool) async throws -> LibraryStreamQuality? {
            await decisions.update(try Self.stallCommand("stall", ["sessionKey": "player", "playSessionID": "a",
                                                                   "started": started, "waiting": !started]),
                                   now: start.addingTimeInterval(second))
        }
        #expect(try await step(0, started: true) == nil)
        // A retry long afterwards is not already overdue.
        #expect(try await step(300, started: false) == nil)
        #expect(try await step(311, started: false) == nil)
        #expect(try await step(313, started: false) != nil)
    }

    @Test func leavingAndComingBackBeforeItStartsRestartsTheWait() async throws {
        let decisions = StallDecisions()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func step(_ second: Double, _ operation: String) async throws -> LibraryStreamQuality? {
            var value: [String: Any] = ["sessionKey": "player", "playSessionID": "a"]
            if operation == "stall" { value.merge(["started": false, "waiting": true, "hasFrame": false]) { _, new in new } }
            return await decisions.update(try Self.stallCommand(operation, value), now: start.addingTimeInterval(second))
        }
        _ = try await step(0, "started")
        #expect(try await step(5, "stall") == nil)
        _ = try await step(60, "seekGrace")
        #expect(try await step(61, "stall") == nil)
        #expect(try await step(73, "stall") != nil)
    }

    @Test(arguments: [(false, 25.0), (true, 101.0)])
    func aNewStreamGetsItsOwnStartupAllowance(transcoding: Bool, steps: Double) async throws {
        let decisions = StallDecisions()
        let start = Date(timeIntervalSince1970: 1_000_000)
        func step(_ second: Double, _ stream: String) async throws -> LibraryStreamQuality? {
            let command = try Self.stallCommand("stall", ["sessionKey": "player", "playSessionID": stream,
                                                           "hasFrame": false, "transcoding": transcoding])
            return await decisions.update(command, now: start.addingTimeInterval(second))
        }
        _ = await decisions.update(try Self.stallCommand("started", ["sessionKey": "player", "playSessionID": "a"]), now: start)
        // The new stream appears 10 s in, long after the player started.
        #expect(try await step(10, "b") == nil)
        #expect(try await step(15, "b") == nil)
        #expect(try await step(steps, "b") != nil)
    }
}
