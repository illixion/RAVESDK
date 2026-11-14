import Foundation
import Network
import Testing
@testable import RAVEBroadcast

/// The client against a fake obs-websocket v5 server on loopback: the Hello
/// and Identify handshake with the protocol's challenge authentication, and
/// the requests that set OBS up for a feed.
@Suite("OBS client")
struct RAVEOBSClientTests {

    @Test func theAuthenticationIsTheProtocolsDoubleHash() {
        // base64(sha256(base64(sha256(password + salt)) + challenge)), computed with Python's hashlib.
        let got = RAVEOBSClient.authentication(password: "supersecret",
                                                salt: "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=",
                                                challenge: "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=")
        #expect(got == "sQBlPUYd9mki/3XVFBp4Pt08FCMWdMVIqnFWdEitUME=")
    }

    @Test func itIdentifiesWithThePasswordAndRefusesWithoutIt() async throws {
        let server = try FakeOBS(password: "letmein")
        defer { server.stop() }
        let port = try await server.ready()

        let good = RAVEOBSClient(host: "127.0.0.1", port: port, password: "letmein", timeout: 2)
        try await good.connect()
        #expect(try await good.currentProgramScene() == "Scene")
        await good.close()

        let none = RAVEOBSClient(host: "127.0.0.1", port: port, password: nil, timeout: 2)
        await #expect(throws: RAVEOBSClient.Failure.authRequired) { try await none.connect() }

        let wrong = RAVEOBSClient(host: "127.0.0.1", port: port, password: "nope", timeout: 2)
        await #expect(throws: RAVEOBSClient.Failure.authFailed) { try await wrong.connect() }
    }

    @Test func theMediaSourceIsCreatedOnceThenUpdated() async throws {
        let server = try FakeOBS(password: nil)
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        #expect(try await client.ensureMediaSource(named: "Program feed", url: "rtsp://127.0.0.1:8554/program"))
        #expect(try await client.ensureMediaSource(named: "Program feed", url: "rtsp://127.0.0.1:8554/other") == false)
        let requests = server.requests
        #expect(requests.map(\.type) == ["GetCurrentProgramScene", "CreateInput",
                                         "GetCurrentProgramScene", "CreateInput", "SetInputSettings"])
        let create = requests[1].data
        #expect(create["sceneName"]?.string == "Scene")
        #expect(create["inputKind"]?.string == "ffmpeg_source")
        #expect(create["inputSettings"]?["is_local_file"]?.bool == false)
        #expect(create["inputSettings"]?["buffering_mb"]?.int == 1)
        #expect(create["inputSettings"]?["restart_on_activate"]?.bool == false)
        // A dropped feed shows nothing, so the fallback beneath it is what airs.
        #expect(create["inputSettings"]?["clear_on_media_end"]?.bool == true)
        #expect(requests[4].data["inputSettings"]?["input"]?.string == "rtsp://127.0.0.1:8554/other")
        #expect(requests[4].data["overlay"]?.bool == true)
    }

    @Test func theDelayFilterAndTheSyncOffsetLandOnTheCaptureSource() async throws {
        let server = try FakeOBS(password: nil)
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        try await client.ensureDelayFilter(on: "Capture card", named: "Stream delay", milliseconds: 10_000)
        try await client.ensureDelayFilter(on: "Capture card", named: "Stream delay", milliseconds: 12_000)
        try await client.setAudioSyncOffset(12_000, input: "Capture card")
        let requests = server.requests
        #expect(requests.map(\.type) == ["CreateSourceFilter", "CreateSourceFilter", "SetSourceFilterSettings",
                                         "SetInputAudioSyncOffset"])
        #expect(requests[0].data["filterKind"]?.string == "async_delay_filter")
        #expect(requests[0].data["filterSettings"]?["delay_ms"]?.int == 10_000)
        #expect(requests[2].data["filterSettings"]?["delay_ms"]?.int == 12_000)
        #expect(requests[3].data["inputAudioSyncOffset"]?.int == 12_000)
    }

    @Test func aMissingSourceIsReportedWithOBSsCode() async throws {
        let server = try FakeOBS(password: nil)
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        await #expect(throws: RAVEOBSClient.Failure.request("SetInputAudioSyncOffset", code: RAVEOBSClient.notFound)) {
            try await client.setAudioSyncOffset(500, input: "No such input")
        }
    }

    @Test func theFallbackCardIsMadeOnceAndThenLeftAsThePersonMadeIt() async throws {
        let server = try FakeOBS(password: nil)
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        #expect(try await client.ensureCardScene(named: "Program fallback", text: "Back in a moment"))
        #expect(server.scene("Program fallback") == ["Program fallback background", "Program fallback text"])
        let requests = server.requests
        let background = try #require(requests.first { $0.data["inputKind"]?.string == "color_source_v3" })
        #expect(background.data["inputSettings"]?["width"]?.int == 1920)
        #expect(background.data["inputSettings"]?["height"]?.int == 1080)
        let text = try #require(requests.first { $0.data["inputKind"]?.string == "text_ft2_source_v2" })
        #expect(text.data["inputSettings"]?["text"]?.string == "Back in a moment")
        let transform = try #require(requests.first { $0.type == "SetSceneItemTransform" })
        #expect(transform.data["sceneItemTransform"]?["alignment"]?.int == 0)
        #expect(transform.data["sceneItemTransform"]?["positionX"]?.int == 960)
        #expect(transform.data["sceneItemTransform"]?["positionY"]?.int == 540)

        // The person changes it in OBS; a second go-live doesn't touch it.
        server.setScene("Program fallback", ["My BRB art"])
        let before = server.requests.count
        #expect(try await client.ensureCardScene(named: "Program fallback", text: "Back in a moment") == false)
        #expect(server.requests.dropFirst(before).map(\.type) == ["GetSceneList"])
        #expect(server.scene("Program fallback") == ["My BRB art"])
    }

    @Test func onWindowsTheCardUsesGDIText() async throws {
        let server = try FakeOBS(password: nil, kinds: ["color_source_v3", "text_gdiplus_v2", "text_gdiplus_v3"])
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        try await client.ensureCardScene(named: "Program fallback", text: "Back in a moment")
        let text = try #require(server.requests.first { $0.data["inputKind"]?.string?.hasPrefix("text_") == true })
        #expect(text.data["inputKind"]?.string == "text_gdiplus_v3")
        #expect(text.data["inputSettings"]?["font"]?["face"]?.string == "Arial")
    }

    @Test func theFallbackGoesJustBeneathTheFeedInEverySceneThatHasIt() async throws {
        let server = try FakeOBS(password: nil, scenes: [
            ("Just chatting", ["Webcam", "Program feed", "Alerts"]),
            ("Game", ["Capture card", "Program feed"]),
            ("BRB", ["Image"]),
            ("Program fallback", ["Program fallback background"]),
        ])
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        let holding = try await client.placeBeneath("Program fallback", feed: "Program feed", enabled: true)
        #expect(holding == ["Just chatting", "Game"])
        #expect(server.scene("Just chatting") == ["Webcam", "Program fallback", "Program feed", "Alerts"])
        #expect(server.scene("Game") == ["Capture card", "Program fallback", "Program feed"])
        #expect(server.scene("BRB") == ["Image"])

        // Again: nothing to add or move.
        let before = server.requests.count
        try await client.placeBeneath("Program fallback", feed: "Program feed", enabled: true)
        #expect(!server.requests.dropFirst(before).contains { $0.type.hasPrefix("Create") || $0.type == "SetSceneItemIndex" })

        // A keyed overlay over a game: hidden, not removed.
        try await client.placeBeneath("Program fallback", feed: "Program feed", enabled: false)
        #expect(server.isEnabled("Program fallback", in: "Game") == false)
        #expect(server.scene("Game") == ["Capture card", "Program fallback", "Program feed"])
    }

    @Test func aFallbackMovedAboveTheFeedGoesBackBeneathOneBeneathStays() async throws {
        let server = try FakeOBS(password: nil, scenes: [
            ("Above", ["Webcam", "Program feed", "Alerts", "Program fallback"]),
            ("Below", ["Program fallback", "Webcam", "Program feed"]),
            ("Program fallback", []),
        ])
        defer { server.stop() }
        let client = RAVEOBSClient(host: "127.0.0.1", port: try await server.ready(), timeout: 2)
        try await client.placeBeneath("Program fallback", feed: "Program feed", enabled: true)
        #expect(server.scene("Above") == ["Webcam", "Program fallback", "Program feed", "Alerts"])
        #expect(server.scene("Below") == ["Program fallback", "Webcam", "Program feed"])
    }

    @Test func nothingListeningIsUnreachableNotAHang() async throws {
        // A port that was just free.
        let server = try FakeOBS(password: nil)
        let port = try await server.ready()
        server.stop()
        let client = RAVEOBSClient(host: "127.0.0.1", port: port, timeout: 1)
        let started = Date()
        await #expect(throws: RAVEOBSClient.Failure.unreachable) { try await client.connect() }
        #expect(Date().timeIntervalSince(started) < 5)
    }
}

/// An OBS that speaks obs-websocket v5 over loopback and remembers every
/// request: scenes holding items (bottom first), "Scene" alone by default.
/// Inputs it knows: "Capture card" and whatever the scenes hold. A second
/// create of the same input, scene or filter answers 601, an unknown input or
/// scene 600.
private final class FakeOBS: @unchecked Sendable {
    struct Request: Sendable {
        var type: String
        var data: [String: RAVEOBSValue]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeOBS")
    private let password: String?
    private let lock = NSLock()
    private var _requests: [Request] = []
    private var created: Set<String> = []
    private struct Item {
        var id: Int
        var source: String
        var enabled = true
    }
    private var scenes: [(name: String, items: [Item])]
    private var nextItem = 1
    private let kinds: [String]
    private var connections: [NWConnection] = []
    private static let salt = "c2FsdA=="
    private static let challenge = "Y2hhbGxlbmdl"

    var requests: [Request] { lock.withLock { _requests } }

    /// A scene's sources, bottom first; nil when there's no such scene.
    func scene(_ name: String) -> [String]? {
        lock.withLock { scenes.first { $0.name == name }?.items.map(\.source) }
    }

    func isEnabled(_ source: String, in scene: String) -> Bool? {
        lock.withLock { scenes.first { $0.name == scene }?.items.first { $0.source == source }?.enabled }
    }

    /// What the person made of a scene in OBS.
    func setScene(_ name: String, _ sources: [String]) {
        lock.withLock {
            guard let at = scenes.firstIndex(where: { $0.name == name }) else { return }
            scenes[at].items = sources.map { source in defer { nextItem += 1 }; return Item(id: nextItem, source: source) }
        }
    }

    init(password: String?, scenes: [(String, [String])] = [("Scene", [])],
         kinds: [String] = ["color_source_v3", "ffmpeg_source", "text_ft2_source_v2"]) throws {
        self.password = password
        self.kinds = kinds
        var next = 1
        self.scenes = scenes.map { name, sources in
            (name, sources.map { source in defer { next += 1 }; return Item(id: next, source: source) })
        }
        nextItem = next
        for (_, sources) in scenes { for source in sources { created.insert("input:" + source) } }
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    func ready() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.take() { continuation.resume(returning: Int(listener.port?.rawValue ?? 0)) }
                case .failed(let error):
                    if once.take() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() } }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.hello(connection) }
        }
        connection.start(queue: queue)
    }

    private func hello(_ connection: NWConnection) {
        var data: [String: RAVEOBSValue] = ["obsWebSocketVersion": "5.5.0", "rpcVersion": 1]
        if password != nil { data["authentication"] = ["challenge": .string(Self.challenge), "salt": .string(Self.salt)] }
        send(["op": 0, "d": .object(data)], on: connection)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, error == nil, let content,
                  let json = try? JSONSerialization.jsonObject(with: content) else { return }
            self.handle(RAVEOBSValue(json: json), on: connection)
            self.receive(on: connection)
        }
    }

    private func handle(_ message: RAVEOBSValue, on connection: NWConnection) {
        switch message["op"]?.int {
        case 1:
            if let password {
                let wanted = RAVEOBSClient.authentication(password: password, salt: Self.salt, challenge: Self.challenge)
                guard message["d"]?["authentication"]?.string == wanted else {
                    connection.cancel()
                    return
                }
            }
            send(["op": 2, "d": ["negotiatedRpcVersion": 1]], on: connection)
        case 6:
            guard let body = message["d"], let type = body["requestType"]?.string, let id = body["requestId"]?.string
            else { return }
            var data: [String: RAVEOBSValue] = [:]
            if case .object(let object) = body["requestData"] ?? .null { data = object }
            lock.withLock { _requests.append(Request(type: type, data: data)) }
            let (code, response) = answer(type, data)
            send(["op": 7, "d": ["requestType": .string(type), "requestId": .string(id),
                                 "requestStatus": ["result": .bool(code == 100), "code": .number(Double(code))],
                                 "responseData": .object(response)]], on: connection)
        default:
            break
        }
    }

    private func answer(_ type: String, _ data: [String: RAVEOBSValue]) -> (Int, [String: RAVEOBSValue]) {
        lock.withLock {
            switch type {
            case "GetCurrentProgramScene":
                let name = scenes.first?.name ?? "Scene"
                return (100, ["currentProgramSceneName": .string(name), "sceneName": .string(name)])
            case "GetSceneList":
                return (100, ["scenes": .array(scenes.map { ["sceneName": .string($0.name)] })])
            case "CreateScene":
                let name = data["sceneName"]?.string ?? ""
                guard !scenes.contains(where: { $0.name == name }) else { return (601, [:]) }
                scenes.append((name, []))
                return (100, [:])
            case "GetSceneItemList":
                guard let scene = scenes.first(where: { $0.name == data["sceneName"]?.string }) else { return (600, [:]) }
                return (100, ["sceneItems": .array(scene.items.enumerated().map { index, item in
                    ["sceneItemId": .number(Double(item.id)), "sceneItemIndex": .number(Double(index)),
                     "sourceName": .string(item.source), "sceneItemEnabled": .bool(item.enabled)]
                })])
            case "GetVideoSettings":
                return (100, ["baseWidth": 1920, "baseHeight": 1080, "outputWidth": 1920, "outputHeight": 1080])
            case "GetInputKindList":
                return (100, ["inputKinds": .array(kinds.map { .string($0) })])
            case "CreateInput":
                let name = data["inputName"]?.string ?? ""
                guard created.insert("input:" + name).inserted else { return (601, [:]) }
                return (100, ["sceneItemId": .number(Double(place(name, in: data["sceneName"]?.string ?? "",
                                                                   enabled: data["sceneItemEnabled"]?.bool ?? true)))])
            case "CreateSceneItem":
                let source = data["sourceName"]?.string ?? ""
                guard scenes.contains(where: { $0.name == data["sceneName"]?.string }),
                      created.contains("input:" + source) || scenes.contains(where: { $0.name == source })
                else { return (600, [:]) }
                return (100, ["sceneItemId": .number(Double(place(source, in: data["sceneName"]?.string ?? "",
                                                                   enabled: data["sceneItemEnabled"]?.bool ?? true)))])
            case "SetSceneItemIndex", "SetSceneItemEnabled", "SetSceneItemTransform":
                guard let at = scenes.firstIndex(where: { $0.name == data["sceneName"]?.string }),
                      let from = scenes[at].items.firstIndex(where: { $0.id == data["sceneItemId"]?.int })
                else { return (600, [:]) }
                if type == "SetSceneItemIndex" {
                    let item = scenes[at].items.remove(at: from)
                    scenes[at].items.insert(item, at: min(data["sceneItemIndex"]?.int ?? 0, scenes[at].items.count))
                } else if type == "SetSceneItemEnabled" {
                    scenes[at].items[from].enabled = data["sceneItemEnabled"]?.bool ?? true
                }
                return (100, [:])
            case "CreateSourceFilter":
                let name = (data["sourceName"]?.string ?? "") + "/" + (data["filterName"]?.string ?? "")
                return created.insert("filter:" + name).inserted ? (100, [:]) : (601, [:])
            case "SetInputAudioSyncOffset":
                return data["inputName"]?.string == "Capture card" ? (100, [:]) : (600, [:])
            default:
                return (100, [:])
            }
        }
    }

    /// Puts `source` on top of `scene`; under the lock.
    private func place(_ source: String, in scene: String, enabled: Bool) -> Int {
        guard let at = scenes.firstIndex(where: { $0.name == scene }) else { return 0 }
        defer { nextItem += 1 }
        scenes[at].items.append(Item(id: nextItem, source: source, enabled: enabled))
        return nextItem
    }

    private func send(_ value: RAVEOBSValue, on connection: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: value.json) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "obs", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
