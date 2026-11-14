/*
 RAVEBroadcast - an obs-websocket v5 client.

 OBS 28 and later ship the WebSocket server natively (Tools › WebSocket Server
 Settings, port 4455). This speaks protocol version 5: the Hello / Identify
 handshake with its challenge authentication, then requests one at a time.
 Enough for a broadcaster to set OBS up for its feed: the Media Source that
 plays it, a fallback card beneath it that airs when the feed drops (no one
 has to switch scenes, so it works when the broadcaster has died), a delay
 filter on a capture source and an audio sync offset, so a delayed program and
 the game beside it in OBS can't disagree.

 Lifted from Longwave's companion (`OBSWebSocketClient`, localhost only, browser
 sources) when spatial-ai-character's stream became the second consumer, and
 widened to any host on the network. Longwave still compiles its own copy
 until it switches.

 Hosts, the password and error text stay out of the log.
 */

import CryptoKit
import DebugLog
import Foundation

/// A JSON value in an obs-websocket request or reply.
public enum RAVEOBSValue: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([RAVEOBSValue])
    case object([String: RAVEOBSValue])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: RAVEOBSValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, RAVEOBSValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
    }
    public init(nilLiteral: ()) { self = .null }

    /// From `JSONSerialization`'s output.
    public init(json: Any) {
        switch json {
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID(): self = .bool(value.boolValue)
        case let value as NSNumber: self = .number(value.doubleValue)
        case let value as String: self = .string(value)
        case let value as [Any]: self = .array(value.map(RAVEOBSValue.init(json:)))
        case let value as [String: Any]: self = .object(value.mapValues(RAVEOBSValue.init(json:)))
        default: self = .null
        }
    }

    /// For `JSONSerialization`.
    public var json: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value.rounded() == value && abs(value) < 1e15 ? Int(value) as Any : value
        case .string(let value): value
        case .array(let value): value.map(\.json)
        case .object(let value): value.mapValues(\.json)
        }
    }

    public subscript(key: String) -> RAVEOBSValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var string: String? { if case .string(let value) = self { return value } else { return nil } }
    public var int: Int? { if case .number(let value) = self { return Int(value) } else { return nil } }
    public var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    public var array: [RAVEOBSValue]? { if case .array(let value) = self { return value } else { return nil } }
}

/// One connection to OBS's WebSocket server.
public actor RAVEOBSClient {

    public enum Failure: Error, Equatable, LocalizedError {
        /// Nothing answered, or it wasn't obs-websocket.
        case unreachable
        /// OBS asks for a password and none was given.
        case authRequired
        /// OBS refused the password.
        case authFailed
        /// OBS answered a request with a failure: its `requestStatus.code`
        /// (601 is "already exists", 600 "not found").
        case request(String, code: Int)
        case closed

        public var errorDescription: String? {
            switch self {
            case .unreachable:
                "Couldn't reach OBS. Is it running, with its WebSocket server on (Tools › WebSocket Server Settings), and the port right?"
            case .authRequired:
                "OBS asks for its WebSocket password (Tools › WebSocket Server Settings › Show Connect Info)."
            case .authFailed: "OBS refused the WebSocket password."
            case .request(let type, let code): "OBS refused \(type) (code \(code))."
            case .closed: "The connection to OBS closed."
            }
        }
    }

    /// obs-websocket's codes for an existing and a missing resource.
    public static let alreadyExists = 601
    public static let notFound = 600

    public nonisolated let host: String
    public nonisolated let port: Int
    private let password: String?
    private let timeout: TimeInterval
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var identified = false
    /// One request on the wire at a time: replies are read off one socket.
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(host: String, port: Int = 4455, password: String? = nil, timeout: TimeInterval = 4) {
        self.host = host
        self.port = port
        self.password = password
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        session = URLSession(configuration: configuration)
    }

    /// Opens the socket and identifies. Called by the first request if not
    /// before.
    public func connect() async throws {
        guard !identified else { return }
        guard let url = URL(string: "ws://\(host.contains(":") ? "[\(host)]" : host):\(port)") else {
            throw Failure.unreachable
        }
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()
        let hello: RAVEOBSValue
        do {
            hello = try await receive()
        } catch {
            close()
            throw Failure.unreachable
        }
        guard hello["op"]?.int == 0, let data = hello["d"] else {
            close()
            throw Failure.unreachable
        }
        var identify: [String: RAVEOBSValue] = ["rpcVersion": 1, "eventSubscriptions": 0]
        if let auth = data["authentication"], let challenge = auth["challenge"]?.string, let salt = auth["salt"]?.string {
            guard let password, !password.isEmpty else {
                close()
                throw Failure.authRequired
            }
            identify["authentication"] = .string(Self.authentication(password: password, salt: salt, challenge: challenge))
        }
        try await send(["op": 1, "d": .object(identify)])
        do {
            let reply = try await receive()
            guard reply["op"]?.int == 2 else { throw Failure.authFailed }
        } catch {
            // OBS closes the socket on a bad password rather than replying.
            close()
            throw Failure.authFailed
        }
        identified = true
        RAVEBroadcastLog.broadcast.info("OBS: identified at \(self.host, privacy: .private):\(self.port, privacy: .public)")
    }

    /// One request; the reply's `responseData`.
    @discardableResult
    public func request(_ type: String, _ data: [String: RAVEOBSValue] = [:]) async throws -> RAVEOBSValue {
        await acquire()
        defer { release() }
        try await connect()
        let id = UUID().uuidString
        try await send(["op": 6, "d": ["requestType": .string(type), "requestId": .string(id), "requestData": .object(data)]])
        while true {
            let message = try await receive()
            guard message["op"]?.int == 7, let body = message["d"], body["requestId"]?.string == id else { continue }
            if body["requestStatus"]?["result"]?.bool == true { return body["responseData"] ?? [:] }
            throw Failure.request(type, code: body["requestStatus"]?["code"]?.int ?? -1)
        }
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        identified = false
    }

    /// base64(sha256(base64(sha256(password + salt)) + challenge)), as the
    /// protocol defines it.
    static func authentication(password: String, salt: String, challenge: String) -> String {
        let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
        return Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
    }

    // MARK: - The wire

    private func receive() async throws -> RAVEOBSValue {
        guard let task else { throw Failure.closed }
        let timeout = timeout
        let message = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await task.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw Failure.unreachable
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let raw): data = raw
        @unknown default: return .null
        }
        return RAVEOBSValue(json: try JSONSerialization.jsonObject(with: data))
    }

    private func send(_ message: RAVEOBSValue) async throws {
        guard let task else { throw Failure.closed }
        let data = try JSONSerialization.data(withJSONObject: message.json)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func acquire() async {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

// MARK: - Setting OBS up for a feed

extension RAVEOBSClient {

    /// The scene on air in OBS.
    public func currentProgramScene() async throws -> String {
        let reply = try await request("GetCurrentProgramScene")
        guard let name = reply["currentProgramSceneName"]?.string ?? reply["sceneName"]?.string else {
            throw Failure.request("GetCurrentProgramScene", code: -1)
        }
        return name
    }

    /// Every input's name, of `kind` only when given (`ffmpeg_source`,
    /// `av_capture_input_v2`, `dshow_input`, …).
    public func inputNames(kind: String? = nil) async throws -> [String] {
        let reply = try await request("GetInputList", kind.map { ["inputKind": .string($0)] } ?? [:])
        return (reply["inputs"]?.array ?? []).compactMap { $0["inputName"]?.string }
    }

    /// The Media Source settings that keep an RTSP feed near live: a network
    /// stream, not a file; 1 MB of network buffering; hardware decoding; not
    /// restarted when the source is shown again, kept open while hidden, and
    /// reconnected a second after a drop. When the feed ends it shows nothing
    /// rather than its last frame, so whatever is beneath it (a fallback,
    /// `placeBeneath`) is on air until the feed is back.
    public static func liveMediaSettings(url: String) -> [String: RAVEOBSValue] {
        ["is_local_file": false, "input": .string(url), "buffering_mb": 1, "hw_decode": true,
         "restart_on_activate": false, "close_when_inactive": false, "clear_on_media_end": true,
         "reconnect_delay_sec": 1]
    }

    /// Makes sure a Media Source named `name` plays `url` near live: created
    /// in `scene` (the program scene when nil), or, if it exists already,
    /// given these settings. Returns whether it was created.
    @discardableResult
    public func ensureMediaSource(named name: String, url: String, in scene: String? = nil) async throws -> Bool {
        let settings = Self.liveMediaSettings(url: url)
        let sceneName: String
        if let scene { sceneName = scene } else { sceneName = try await currentProgramScene() }
        do {
            try await request("CreateInput", ["sceneName": .string(sceneName), "inputName": .string(name),
                                              "inputKind": "ffmpeg_source", "inputSettings": .object(settings),
                                              "sceneItemEnabled": true])
            return true
        } catch Failure.request(_, let code) where code == Self.alreadyExists {
            try await request("SetInputSettings", ["inputName": .string(name), "inputSettings": .object(settings),
                                                   "overlay": true])
            return false
        }
    }

    /// Holds `source`'s picture back by `milliseconds` with OBS's "Video Delay
    /// (Async)" filter, named `filter` (added if it isn't there). Only an
    /// async source (a capture card, a camera) takes one; OBS caps it at
    /// 20,000 ms.
    public func ensureDelayFilter(on source: String, named filter: String, milliseconds: Int) async throws {
        let settings: [String: RAVEOBSValue] = ["delay_ms": .number(Double(milliseconds))]
        do {
            try await request("CreateSourceFilter", ["sourceName": .string(source), "filterName": .string(filter),
                                                     "filterKind": "async_delay_filter",
                                                     "filterSettings": .object(settings)])
        } catch Failure.request(_, let code) where code == Self.alreadyExists {
            try await request("SetSourceFilterSettings", ["sourceName": .string(source), "filterName": .string(filter),
                                                          "filterSettings": .object(settings), "overlay": true])
        }
    }

    /// `input`'s audio sync offset, milliseconds (OBS: −950 to 20,000).
    public func setAudioSyncOffset(_ milliseconds: Int, input: String) async throws {
        try await request("SetInputAudioSyncOffset", ["inputName": .string(input),
                                                      "inputAudioSyncOffset": .number(Double(milliseconds))])
    }
}

// MARK: - A fallback beneath the feed

extension RAVEOBSClient {

    /// One source placed in a scene, as `GetSceneItemList` gives it; index 0
    /// is the bottom.
    public struct SceneItem: Sendable, Equatable {
        public var id: Int
        public var index: Int
        public var source: String
        public var enabled: Bool

        public init(id: Int, index: Int, source: String, enabled: Bool) {
            self.id = id
            self.index = index
            self.source = source
            self.enabled = enabled
        }
    }

    /// The canvas (base) size.
    public func canvasSize() async throws -> (width: Int, height: Int) {
        let reply = try await request("GetVideoSettings")
        return (reply["baseWidth"]?.int ?? 1920, reply["baseHeight"]?.int ?? 1080)
    }

    /// Every scene's name.
    public func sceneNames() async throws -> [String] {
        let reply = try await request("GetSceneList")
        return (reply["scenes"]?.array ?? []).compactMap { $0["sceneName"]?.string }
    }

    /// What `scene` holds, bottom first.
    public func sceneItems(in scene: String) async throws -> [SceneItem] {
        let reply = try await request("GetSceneItemList", ["sceneName": .string(scene)])
        return (reply["sceneItems"]?.array ?? []).compactMap { item in
            guard let id = item["sceneItemId"]?.int, let source = item["sourceName"]?.string else { return nil }
            return SceneItem(id: id, index: item["sceneItemIndex"]?.int ?? 0, source: source,
                             enabled: item["sceneItemEnabled"]?.bool ?? true)
        }.sorted { $0.index < $1.index }
    }

    /// The first input kind this OBS has that starts with one of `prefixes`,
    /// in their order, versioned as OBS names it (`text_ft2_source_v2`).
    public func inputKind(startingWith prefixes: [String]) async throws -> String? {
        let reply = try await request("GetInputKindList", ["unversioned": false])
        let kinds = (reply["inputKinds"]?.array ?? []).compactMap(\.string)
        for prefix in prefixes {
            if let kind = kinds.filter({ $0.hasPrefix(prefix) }).max() { return kind }
        }
        return nil
    }

    /// Makes a scene named `name` that is a plain card: a canvas-sized
    /// `background` (OBS's ABGR, opaque charcoal by default) and `text`
    /// centred on it. A scene by that name already there is left exactly as
    /// it is, so the person can make it their own in OBS. Returns whether it
    /// was made. The text needs OBS's text source (FreeType on macOS and
    /// Linux, GDI+ on Windows); without one the card is the colour alone.
    @discardableResult
    public func ensureCardScene(named name: String, text: String, background: UInt32 = 0xFF1E_1A18) async throws -> Bool {
        if try await sceneNames().contains(name) { return false }
        do {
            try await request("CreateScene", ["sceneName": .string(name)])
        } catch Failure.request(_, let code) where code == Self.alreadyExists {
            return false
        }
        let canvas = try await canvasSize()
        try await addInput(to: name, named: "\(name) background", kind: "color_source_v3",
                           settings: ["color": .number(Double(background)), "width": .number(Double(canvas.width)),
                                      "height": .number(Double(canvas.height))])
        guard let kind = try await inputKind(startingWith: ["text_ft2_source", "text_gdiplus"]) else { return true }
        let windows = kind.hasPrefix("text_gdiplus")
        var settings: [String: RAVEOBSValue] = [
            "text": .string(text),
            "font": ["face": windows ? "Arial" : "Helvetica", "size": 96, "style": "Regular", "flags": 0],
        ]
        if windows {
            settings["color"] = .number(Double(0xFF_FFFF))
        } else {
            settings["color1"] = .number(Double(UInt32.max))
            settings["color2"] = .number(Double(UInt32.max))
        }
        let item = try await addInput(to: name, named: "\(name) text", kind: kind, settings: settings)
        // Alignment 0 is the centre: the text's middle sits on the canvas's.
        try await request("SetSceneItemTransform", [
            "sceneName": .string(name), "sceneItemId": .number(Double(item)),
            "sceneItemTransform": ["alignment": 0, "positionX": .number(Double(canvas.width) / 2),
                                   "positionY": .number(Double(canvas.height) / 2)],
        ])
        return true
    }

    /// Creates an input in `scene`, or places the existing input of that
    /// name there (input names are global in OBS). Returns its scene item.
    @discardableResult
    private func addInput(to scene: String, named name: String, kind: String,
                          settings: [String: RAVEOBSValue]) async throws -> Int {
        do {
            let reply = try await request("CreateInput", ["sceneName": .string(scene), "inputName": .string(name),
                                                          "inputKind": .string(kind), "inputSettings": .object(settings),
                                                          "sceneItemEnabled": true])
            return reply["sceneItemId"]?.int ?? 0
        } catch Failure.request(_, let code) where code == Self.alreadyExists {
            let reply = try await request("CreateSceneItem", ["sceneName": .string(scene), "sourceName": .string(name),
                                                              "sceneItemEnabled": true])
            return reply["sceneItemId"]?.int ?? 0
        }
    }

    /// Puts `source` (a fallback scene) beneath `feed` in every scene that
    /// holds `feed`, shown or hidden: added just under it where it is
    /// missing, moved just under it where it sits above, and left where it
    /// is when it is anywhere beneath already. With the feed's Media Source
    /// clearing when the feed ends (`liveMediaSettings`), it is what goes on
    /// air when the feed drops, the app's death included, with nobody
    /// switching scenes. Returns the scenes that hold the feed.
    @discardableResult
    public func placeBeneath(_ source: String, feed: String, enabled: Bool) async throws -> [String] {
        var holding: [String] = []
        for scene in try await sceneNames() where scene != source {
            let items = try await sceneItems(in: scene)
            guard let feedItem = items.first(where: { $0.source == feed }) else { continue }
            holding.append(scene)
            if let placed = items.first(where: { $0.source == source }) {
                if placed.index > feedItem.index {
                    try await setIndex(of: placed.id, in: scene, to: feedItem.index)
                }
                if placed.enabled != enabled {
                    try await request("SetSceneItemEnabled", ["sceneName": .string(scene),
                                                              "sceneItemId": .number(Double(placed.id)),
                                                              "sceneItemEnabled": .bool(enabled)])
                }
            } else {
                let reply = try await request("CreateSceneItem", ["sceneName": .string(scene),
                                                                  "sourceName": .string(source),
                                                                  "sceneItemEnabled": .bool(enabled)])
                // A new item goes on top; taking the feed's index puts it just under the feed.
                if let id = reply["sceneItemId"]?.int { try await setIndex(of: id, in: scene, to: feedItem.index) }
            }
        }
        return holding
    }

    private func setIndex(of item: Int, in scene: String, to index: Int) async throws {
        try await request("SetSceneItemIndex", ["sceneName": .string(scene), "sceneItemId": .number(Double(item)),
                                                "sceneItemIndex": .number(Double(index))])
    }
}
