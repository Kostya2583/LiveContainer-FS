//
//  FlekSignClient.swift
//  LiveContainerSwiftUI
//
//  FlekSt0re's signing server, which signs an IPA it keeps for one device:
//  the way FlekDeck's own update is signed for this iPhone (FlekSelfInstall).
//
//  It is asked over socket.io: start_sign with the device, its stream and the
//  file, then callbacks while it signs, until one says it is done, with the
//  signed file's name, or why not. That much socket.io is spoken here over
//  URLSession's own WebSocket: one event out, one kind back, and the pings.
//
//  The signed file waits on the server for one download, and is then deleted.
//

import Foundation

enum FlekSignServer {
    /// The signing server, or its test one where FlekDevServers has it.
    static var base: String {
        FlekDevServers.address(for: "sign") ?? "https://sign.flekstore.com"
    }

    static var isTest: Bool {
        FlekDevServers.address(for: "sign") != nil
    }

    /// Where iOS gets the manifest it installs a signed file from. An app can
    /// hand iOS an app to install only through such a manifest, on HTTPS.
    /// FlekSt0re's API makes one for a catalog app on a stream, with the
    /// catalog's name and version, pointing at the signing server's download
    /// of the file. The live API's point at the live signing server, so the
    /// test server's come from the API FlekDevServers names beside it, or
    /// there are none.
    private static var manifestBase: String? {
        isTest ? FlekDevServers.address(for: "signManifest") : FlekStoreAPI.base
    }

    static var hasManifests: Bool {
        manifestBase != nil
    }

    /// The manifest for `file`, signed on `stream` as `bundleID`, shown as
    /// catalog app `app`.
    static func manifest(app: Int, stream: Int, file: String, bundleID: String) -> URL? {
        guard let manifestBase,
              let name = file.addingPercentEncoding(withAllowedCharacters: .flekURLUnreserved),
              let bundle = bundleID.addingPercentEncoding(withAllowedCharacters: .flekURLUnreserved) else { return nil }
        return URL(string: "\(manifestBase)/app/plist/\(app)/\(stream)?filename=\(name)&bundle_id=\(bundle)")
    }
}

/// What the signing server is doing, as its callbacks say.
enum FlekSignProgress: Equatable {
    case preparing
    case signing(done: Int, total: Int)
    case finishing
}

struct FlekSignResult: Equatable {
    /// The signed file's name on the server.
    let file: String
    /// The bundle ID it was signed with, where the server says.
    let bundleID: String?
}

enum FlekSignError: Error, Equatable {
    /// The server couldn't be reached, or the connection broke off.
    case connection
    /// It took longer than signing ever should.
    case timedOut
    /// The server said no, with its reason where it gave one.
    case refused(String)
}

enum FlekSignClient {
    /// How long a signing may take, from asking to the signed file's name.
    /// The test server signs FlekDeck in seconds.
    private static let limit: TimeInterval = 180
    /// How long the server may take to answer at all.
    private static let connectLimit: TimeInterval = 15

    /// Longer than the server goes between pings, which keep it talking.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Signs `file`, as the server has it, for `device` on `stream`, telling
    /// `progress` how it goes. One signing for each connection, as the
    /// server wants.
    static func sign(file: String, stream: Int, device: Int,
                     progress: @escaping @MainActor (FlekSignProgress) -> Void) async throws -> FlekSignResult {
        guard var components = URLComponents(string: FlekSignServer.base) else { throw FlekSignError.connection }
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = "/socket.io/"
        components.queryItems = [
            URLQueryItem(name: "EIO", value: "4"),
            URLQueryItem(name: "transport", value: "websocket"),
        ]
        guard let url = components.url else { throw FlekSignError.connection }
        let request = try startSign(file: file, stream: stream, device: device)

        let socket = session.webSocketTask(with: url)
        let started = Date()
        socket.resume()
        // Cancelling the socket ends whatever is waiting on it.
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            socket.cancel(with: .goingAway, reason: nil)
        }
        let connectDeadline = Task {
            try await Task.sleep(nanoseconds: UInt64(connectLimit * 1_000_000_000))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            deadline.cancel()
            connectDeadline.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }

        do {
            // Engine.IO's open packet first, then the default namespace.
            guard try await text(from: socket).hasPrefix("0") else { throw FlekSignError.connection }
            connectDeadline.cancel()
            try await socket.send(.string("40"))
            var hasAsked = false
            while true {
                let packet = try await text(from: socket)
                if packet == "2" {
                    try await socket.send(.string("3"))
                } else if packet.hasPrefix("40") {
                    guard !hasAsked else { continue }
                    hasAsked = true
                    try await socket.send(.string(request))
                    await progress(.preparing)
                } else if packet.hasPrefix("44") {
                    throw FlekSignError.refused(reason(in: packet))
                } else if packet.hasPrefix("41") || packet == "1" {
                    throw FlekSignError.connection
                } else if packet.hasPrefix("42"), let callback = callback(in: packet) {
                    let message = (callback["message"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    // "process" while it works, then true or false.
                    if callback["status"] is String {
                        await progress(step(in: message))
                    } else if callback["status"] as? Bool == true {
                        guard !message.isEmpty else { throw FlekSignError.refused("") }
                        try? await socket.send(.string("41"))
                        return FlekSignResult(file: message, bundleID: callback["bundle_id"] as? String)
                    } else {
                        throw FlekSignError.refused(message)
                    }
                }
            }
        } catch let error as FlekSignError {
            throw error
        } catch {
            throw Date().timeIntervalSince(started) >= limit - 1 ? FlekSignError.timedOut : FlekSignError.connection
        }
    }

    /// The start_sign event: the file as the server has it, its name and
    /// bundle ID left as they are signed.
    private static func startSign(file: String, stream: Int, device: Int) throws -> String {
        let payload: [String: Any] = [
            "stream": stream,
            "device_id": device,
            "file": file,
            "app_name": false,
            "bundle_id": "",
        ]
        let data = try JSONSerialization.data(withJSONObject: ["start_sign", payload])
        return "42" + String(decoding: data, as: UTF8.self)
    }

    private static func text(from socket: URLSessionWebSocketTask) async throws -> String {
        switch try await socket.receive() {
        case .string(let text):
            return text
        case .data(let data):
            return String(decoding: data, as: UTF8.self)
        @unknown default:
            return ""
        }
    }

    /// What a callback event carries: nil for any other event.
    private static func callback(in packet: String) -> [String: Any]? {
        guard let start = packet.firstIndex(of: "["),
              let event = try? JSONSerialization.jsonObject(with: Data(packet[start...].utf8)) as? [Any],
              event.first as? String == "callback" else { return nil }
        return event.dropFirst().first as? [String: Any]
    }

    /// Why the server wouldn't let FlekDeck in, where it says.
    private static func reason(in packet: String) -> String {
        guard let start = packet.firstIndex(of: "{"),
              let answer = try? JSONSerialization.jsonObject(with: Data(packet[start...].utf8)) as? [String: Any]
        else { return "" }
        return answer["message"] as? String ?? ""
    }

    /// The step a callback's message tells of. "Signed files 3/40" counts
    /// them, "Archiving ipa..." is the end, and the rest is getting ready.
    private static func step(in message: String) -> FlekSignProgress {
        if let range = message.range(of: #"\d+\s*/\s*\d+"#, options: .regularExpression) {
            let numbers = message[range].split(separator: "/")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if numbers.count == 2, numbers[1] > 0 {
                return .signing(done: min(numbers[0], numbers[1]), total: numbers[1])
            }
        }
        if message.range(of: "archiv", options: .caseInsensitive) != nil {
            return .finishing
        }
        return .preparing
    }
}

extension CharacterSet {
    /// What a URL can carry as it is, in a query's value say: the rest is
    /// percent-encoded.
    static let flekURLUnreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
}
