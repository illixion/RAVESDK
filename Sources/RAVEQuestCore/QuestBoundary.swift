// The C ABI of the Quest core and the envelope of its JSON boundary.
//
// Every reply is a JSON object with `protocolVersion`, and the caller's
// `requestID` when it sent one. A failure adds a stable `errorCode` and a
// readable `error`; neither carries a server address, a title or a credential.
// Every command has an overall deadline, so a server that never answers ends as
// `timeout` and not as a worker thread that never returns.
import Foundation
import Dispatch
import RAVEMediaCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif

let questProtocolVersion = 1

/// Failures the operations raise themselves; `questFailure` maps the rest.
enum CoreFailure: Error, Equatable {
    case invalidCommand, noSource, downloadsForbidden
    case stashHTTP(Int)
}

/// The stable code and the message a failure reaches Kotlin with.
func questFailure(_ error: Error) -> (code: String, message: String) {
    switch error {
    case JellyfinHTTP.Failure.http(let status):
        return ("http_\(status)", "Jellyfin HTTP \(status). Check the server or account permissions.")
    case CoreFailure.stashHTTP(let status):
        return ("http_\(status)", "Stash HTTP \(status). Check the server and API key.")
    case CoreFailure.invalidCommand: return ("invalid_command", "The request is invalid.")
    case CoreFailure.noSource: return ("no_media_source", "Jellyfin did not provide a playable media source.")
    case CoreFailure.downloadsForbidden:
        return ("download_not_allowed", "This Jellyfin account or item does not allow downloading.")
    case is DecodingError: return ("bad_response", "The server's answer could not be read.")
    case is CancellationError: return ("cancelled", "The request was cancelled.")
    case let failure as URLError:
        switch failure.code {
        case .timedOut: return ("timeout", "The server did not answer in time.")
        case .cancelled: return ("cancelled", "The request was cancelled.")
        default: return ("network", "Could not reach the server.")
        }
    default: return ("request_failed", "Request failed. Check the server, sign-in and media format.")
    }
}

/// `body` in the envelope every reply has.
func questReply(_ body: [String: Any], requestID: String?) -> String {
    var reply = body
    reply["protocolVersion"] = questProtocolVersion
    if let requestID { reply["requestID"] = requestID }
    guard JSONSerialization.isValidJSONObject(reply),
          let data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) else {
        return #"{"error":"The reply could not be written.","errorCode":"request_failed","protocolVersion":1}"#
    }
    return String(decoding: data, as: UTF8.self)
}

private func questReply(failure: (code: String, message: String), requestID: String?) -> String {
    questReply(["errorCode": failure.code, "error": failure.message], requestID: requestID)
}

/// The first answer wins: a command that answers after its deadline is ignored.
private final class Reply: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var text: String?

    func resolve(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        guard text == nil else { return }
        text = value
        ready.signal()
    }

    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

/// Caller owns the returned buffer and releases it with rave_quest_free.
@_cdecl("rave_quest_call")
public func questCall(_ input: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let input else { return nil }
    let data = Data(String(cString: input).utf8)
    guard let command = try? JSONDecoder().decode(Command.self, from: data) else {
        return strdup(questReply(failure: ("invalid_command", "Invalid core command."), requestID: nil))
    }
    let requestID = command.requestID
    let reply = Reply()
    let task = Task.detached {
        do { reply.resolve(questReply(try await execute(command), requestID: requestID)) }
        catch { reply.resolve(questReply(failure: questFailure(error), requestID: requestID)) }
    }
    if reply.ready.wait(timeout: .now() + .milliseconds(command.deadline)) == .timedOut {
        reply.resolve(questReply(failure: ("timeout", "The server did not answer in time."), requestID: requestID))
        task.cancel()
    }
    return strdup(reply.value ?? "")
}
@_cdecl("rave_quest_free")
public func questFree(_ pointer: UnsafeMutablePointer<CChar>?) { free(pointer) }
