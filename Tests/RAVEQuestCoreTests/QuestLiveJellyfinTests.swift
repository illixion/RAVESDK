import Foundation
import Testing
@testable import RAVEQuestCore

/// The core against a real, disposable Jellyfin (Hypnos's
/// `scripts/dev-jellyfin.sh up`), for what a stub can't settle: the server's
/// own answers. Skipped unless the environment names one:
///
///     QUEST_JELLYFIN_URL=http://127.0.0.1:8097 QUEST_JELLYFIN_USER=… \
///     QUEST_JELLYFIN_PASSWORD=… swift test --filter QuestLiveJellyfin
///
/// Whatever it changes on the server it puts back.
@Suite("Quest core against a disposable Jellyfin", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["QUEST_JELLYFIN_URL"] != nil))
struct QuestLiveJellyfinTests {
    @Test func libraryPlaybackAndOfflineSync() async throws {
        let environment = ProcessInfo.processInfo.environment
        let server = try #require(environment["QUEST_JELLYFIN_URL"])
        let client = "MediaBrowser Client=\"Convolution\", Device=\"Quest core test\", DeviceId=\"quest-core-live-test\", Version=\"0.2\""
        var base: [String: Any] = ["server": server, "authorization": client]

        func run(_ operation: String, _ extra: [String: Any] = [:]) async throws -> [String: Any] {
            var command = base
            command["operation"] = operation
            command.merge(extra) { _, new in new }
            let input = String(decoding: try JSONSerialization.data(withJSONObject: command), as: UTF8.self)
            let text = await QuestPlaybackTests.rawCall(input)
            let reply = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            #expect(reply["protocolVersion"] as? Int == 1)
            #expect(reply["errorCode"] == nil, "\(operation): \(reply["errorCode"] ?? "")")
            return reply
        }
        func items(_ reply: [String: Any]) -> [[String: Any]] { reply["items"] as? [[String: Any]] ?? [] }

        let login = try await run("login", ["username": environment["QUEST_JELLYFIN_USER"] ?? "",
                                            "password": environment["QUEST_JELLYFIN_PASSWORD"] ?? ""])
        let token = try #require(login["accessToken"] as? String)
        base["userID"] = try #require(login["userID"] as? String)
        base["authorization"] = "\(client), Token=\"\(token)\""

        let home = try await run("home")
        #expect(!(home["shelves"] as? [[String: Any]] ?? []).isEmpty)

        let movies = try await run("browse", ["itemType": "Movie", "limit": 100])
        #expect(!items(movies).isEmpty)
        #expect(items(movies).allSatisfy { $0["type"] as? String == "Movie" })
        let shows = try await run("browse", ["itemType": "Series"])
        let show = try #require(items(shows).first?["id"] as? String)
        let seasons = try await run("seasons", ["seriesID": show])
        let season = try #require(items(seasons).first?["id"] as? String)
        #expect(items(seasons).allSatisfy { $0["type"] as? String == "Season" })
        let episodes = try await run("episodes", ["seriesID": show, "seasonID": season, "limit": 2])
        #expect(items(episodes).count <= 2)
        #expect(items(episodes).allSatisfy { $0["seasonID"] as? String == season })
        _ = try await run("nextUp", ["seriesID": show])
        let collections = try await run("browse", ["itemType": "BoxSet"])
        let box = try #require(items(collections).first?["id"] as? String)
        #expect(!items(try await run("browse", ["parentID": box, "recursive": false])).isEmpty)

        // DTS-HD with no DTS decoder: the server copies the picture and converts the sound alone.
        if let dts = items(movies).first(where: { ($0["name"] as? String)?.hasPrefix("DTS Cut") == true })?["id"] as? String {
            let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.headset))
            let converted = try await run("playback", ["itemID": dts, "capabilities": capabilities])
            #expect((converted["streaming"] as? [String: Any])?["method"] as? String == "audioTranscode")
            var request = URLRequest(url: try #require(URL(string: converted["url"] as? String ?? "")))
            request.setValue(base["authorization"] as? String, forHTTPHeaderField: "Authorization")
            let playlist = String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
            #expect(playlist.contains("hvc1") && playlist.contains("fLaC"), "\(playlist)")
            let facts = try await run("mediaInfo", ["itemID": dts, "capabilities": capabilities])
            #expect((facts["video"] as? [String: Any])?["codec"] as? String == "hevc")
            #expect((facts["levels"] as? [[String: Any]])?.isEmpty == false)
            _ = try await run("transcodingInfo", [:])
            _ = try await run("stopEncoding", ["playSessionID": converted["playSessionID"] ?? ""])
        }

        // TrueHD beside an E-AC-3 object track: the level is the video's bitrate
        // and the sound is converted losslessly, until the lowest levels, where
        // the object track is sent as it is. The dev server encodes no HEVC, so
        // the picture arrives at the size predicted for H.264.
        if let both = items(movies).first(where: { ($0["name"] as? String)?.hasPrefix("DolbyElement4K") == true })?["id"] as? String {
            let capabilities = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlaybackPlannerTests.quest3))
            for (quality, sound, substituted) in [("mbps40", "fLaC", false), ("mbps20", "fLaC", false),
                                                  ("mbps10", "fLaC", false), ("mbps4", "ec-3", true)] {
                let plan = try await run("playback", ["itemID": both, "capabilities": capabilities, "quality": quality])
                let streaming = try #require(plan["streaming"] as? [String: Any])
                #expect((streaming["substitutedAudio"] != nil) == substituted, "\(quality)")
                let video = try #require(streaming["video"] as? [String: Any])
                let width = try #require((video["fallbackWidth"] ?? video["targetWidth"]) as? Int)
                var request = URLRequest(url: try #require(URL(string: plan["url"] as? String ?? "")))
                request.setValue(base["authorization"] as? String, forHTTPHeaderField: "Authorization")
                let playlist = String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
                #expect(playlist.contains(sound), "\(quality): \(playlist)")
                #expect(playlist.contains("RESOLUTION=\(width)x"), "\(quality) expected \(width): \(playlist)")
                _ = try await run("stopEncoding", ["playSessionID": plan["playSessionID"] ?? ""])
            }
        }

        // A movie the run may change: restored below.
        let target = try #require(items(movies).first {
            ($0["name"] as? String)?.hasPrefix("Caption") == true
        }?["id"] as? String ?? items(movies).last?["id"] as? String)
        let before = try #require(try await run("item", ["itemID": target])["item"] as? [String: Any])
        let wasPlayed = before["played"] as? Bool ?? false

        let plan = try await run("playback", ["itemID": target, "quality": "mbps4"])
        let session = try #require(plan["playSessionID"] as? String)
        _ = try await run("started", ["itemID": target, "playSessionID": session, "position": 1.0, "playMethod": "DirectPlay"])
        _ = try await run("progress", ["itemID": target, "playSessionID": session, "position": 2.0])
        _ = try await run("stopEncoding", ["playSessionID": session])
        _ = try await run("stopped", ["itemID": target, "playSessionID": session, "position": 2.0])
        _ = try await run("segments", ["itemID": target])
        if let track = (plan["subtitles"] as? [[String: Any]])?.first(where: { $0["playable"] as? Bool == true }) {
            let file = try await run("subtitleFile", ["itemID": target, "sourceID": plan["sourceID"] ?? "",
                                                      "trackIndex": track["index"] ?? 0])
            #expect((file["text"] as? String)?.hasPrefix("WEBVTT") == true)
        }

        _ = try await run("state", ["itemID": target, "favorite": true])
        #expect((try await run("item", ["itemID": target])["item"] as? [String: Any])?["favorite"] as? Bool == true)
        _ = try await run("state", ["itemID": target, "favorite": before["favorite"] as? Bool ?? false])

        // Offline: finishing marks it watched; a later partial position keeps that.
        let now = Date().timeIntervalSince1970
        let finished = try await run("offlineProgress", ["itemID": target, "position": 0, "played": true, "watchedAt": now])
        #expect(finished["applied"] as? Bool == true)
        let partial = try await run("offlineProgress", ["itemID": target, "position": 5, "played": false, "watchedAt": now + 120])
        #expect(partial["applied"] as? Bool == true)
        let synced = try #require(try await run("item", ["itemID": target])["item"] as? [String: Any])
        #expect(synced["played"] as? Bool == true)
        #expect(synced["position"] as? Double == 5)
        // Something older than what the server has is left alone.
        let stale = try await run("offlineProgress", ["itemID": target, "position": 9, "watchedAt": now - 3600])
        #expect(stale["applied"] as? Bool == false)

        _ = try await run("offlineProgress", ["itemID": target, "position": before["position"] as? Double ?? 0,
                                              "watchedAt": now + 240])
        if !wasPlayed { _ = try await run("state", ["itemID": target, "played": false]) }
    }
}
