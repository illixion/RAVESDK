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

/// A one-scene OBS that speaks obs-websocket v5 over loopback and remembers
/// every request. Inputs it knows: "Capture card". A second create of the same
/// input or filter answers 601, an unknown input 600.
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
    private var connections: [NWConnection] = []
    private static let salt = "c2FsdA=="
    private static let challenge = "Y2hhbGxlbmdl"

    var requests: [Request] { lock.withLock { _requests } }

    init(password: String?) throws {
        self.password = password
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
                return (100, ["currentProgramSceneName": "Scene", "sceneName": "Scene"])
            case "CreateInput":
                let name = data["inputName"]?.string ?? ""
                return created.insert("input:" + name).inserted ? (100, ["sceneItemId": 7]) : (601, [:])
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
