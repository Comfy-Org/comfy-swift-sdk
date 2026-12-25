//
//  RouterRealtimeLoopbackTests.swift
//  ComfySwiftSDKTests
//
//  The production socket against a server on this machine: what `URLSession` itself does with an
//  upgrade, a refusal and a close, which the fake socket can only assume.
//

import Testing
import Foundation
import CryptoKit
import Network
@testable import ComfySwiftSDK

/// Answers each connection with fixed bytes, on a port the system picks.
private final class LoopbackServer: @unchecked Sendable {
    enum Answer {
        case refuse(String)
        /// Accepts, then sends these frames.
        case accept([Data])
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback")
    private let answer: Answer
    private let lock = NSLock()
    private var _requests: [String] = []
    private var _received = Data()
    private var connections: [NWConnection] = []

    var requests: [String] { lock.lock(); defer { lock.unlock() }; return _requests }
    var received: Data { lock.lock(); defer { lock.unlock() }; return _received }

    init(_ answer: Answer) throws {
        self.answer = answer
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        let ready = RouterRealtimeOneShot<UInt16>()
        listener.stateUpdateHandler = { [listener] state in
            switch state {
            case .ready: ready.settle(.success(listener.port?.rawValue ?? 0))
            case .failed(let error): ready.settle(.failure(error))
            default: break
            }
        }
        listener.start(queue: queue)
        return URL(string: "ws://127.0.0.1:\(try await ready.value())/v2/rt")!
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        readHead(connection, Data())
    }

    private func readHead(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            let head = soFar + (data ?? Data())
            let text = String(decoding: head, as: UTF8.self)
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if !done, error == nil { readHead(connection, head) }
                return
            }
            lock.lock(); _requests.append(text); lock.unlock()
            switch answer {
            case .refuse(let headers):
                let bytes = Data("HTTP/1.1 \(headers)\r\nContent-Length: 2\r\n\r\n{}".utf8)
                connection.send(content: bytes, completion: .contentProcessed { _ in })
                // Keeps counting, so an upgrade repeated on this same connection is seen too.
                if !done, error == nil { readHead(connection, Data(head[end.upperBound...])) }
            case .accept(let frames):
                let key = text.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
                    .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
                let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                var bytes = Data("""
                    HTTP/1.1 101 Switching Protocols\r
                    Upgrade: websocket\r
                    Connection: Upgrade\r
                    Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r
                    Sec-WebSocket-Protocol: comfy-realtime.v1\r
                    X-Comfy-Request-Id: rid-loop\r
                    \r

                    """.utf8)
                frames.forEach { bytes.append($0) }
                connection.send(content: bytes, completion: .contentProcessed { _ in })
                drain(connection)
            }
        }
    }

    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            if let data { lock.lock(); _received.append(data); lock.unlock() }
            if !done, error == nil { drain(connection) }
        }
    }
}

private func frame(_ opcode: UInt8, _ payload: [UInt8]) -> Data {
    Data([0x80 | opcode, UInt8(payload.count)] + payload)
}

@Suite("RouterRealtime — real socket over loopback", .serialized, .timeLimit(.minutes(1)))
struct RouterRealtimeLoopbackTests {

    private func channel(_ url: URL) -> RouterRealtimeChannel {
        var request = URLRequest(url: url)
        request.setValue("comfy-realtime.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        request.setValue("secret-api-key", forHTTPHeaderField: "X-API-Key")
        request.timeoutInterval = 20
        let session = URLSession(configuration: ComfySDKInfo.sessionConfiguration())
        return RouterRealtimeChannel(socket: URLSessionRealtimeSocket(session: session, request: request))
    }

    @Test func opens_reads_and_reports_a_code_urlsession_does_not_name() async throws {
        let server = try LoopbackServer(.accept([
            frame(1, Array("hi".utf8)), frame(2, [1, 2]), frame(8, [0x03, 0xF4] + Array("restart".utf8)),
        ]))
        defer { server.stop() }
        let channel = channel(try await server.start())

        let opened = try await channel.open()
        #expect(opened.subprotocol == "comfy-realtime.v1")
        #expect(opened.requestId == "rid-loop")
        #expect(try await channel.receive() == .text("hi"))
        #expect(try await channel.receive() == .data(Data([1, 2])))
        #expect(try await channel.receive() == nil)
        #expect(channel.closeInfo == RouterRealtimeClose(code: .serviceRestart, reason: "restart"))

        let sent = try #require(server.requests.first).lowercased()
        #expect(sent.contains("x-api-key: secret-api-key"))
        #expect(sent.contains("x-comfy-client: comfyswiftsdk/"))
    }

    /// The close arrives in the same bytes as the last message, and must not overtake it.
    @Test func messages_sent_with_the_close_are_all_delivered() async throws {
        for _ in 0..<25 {
            let server = try LoopbackServer(.accept([
                frame(1, Array("a".utf8)), frame(1, Array("last".utf8)), frame(8, [0x03, 0xE8]),
            ]))
            defer { server.stop() }
            let channel = channel(try await server.start())
            _ = try await channel.open()
            var frames: [RouterRealtimeFrame] = []
            while let frame = try await channel.receive() { frames.append(frame) }
            #expect(frames == [.text("a"), .text("last")])
            #expect(channel.closeInfo?.code == .normal)
        }
    }

    @Test func dropping_an_open_channel_sends_a_close_frame() async throws {
        let server = try LoopbackServer(.accept([]))
        defer { server.stop() }
        let url = try await server.start()
        func openAndDrop() async throws { _ = try await channel(url).open() }
        try await openAndDrop()
        for _ in 0..<500 where server.received.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.received.first == 0x88)
    }

    /// Codes `URLSessionWebSocketTask.CloseCode` has no name for still go out as asked.
    @Test(arguments: [1012, 3001])
    func an_unnamed_close_code_is_sent_unchanged(code: Int) async throws {
        let server = try LoopbackServer(.accept([]))
        defer { server.stop() }
        let channel = channel(try await server.start())
        _ = try await channel.open()
        channel.close(code: RouterRealtimeCloseCode(rawValue: code), reason: "")
        for _ in 0..<500 where server.received.count < 8 { try await Task.sleep(nanoseconds: 10_000_000) }
        // A client frame is masked: opcode, length, four mask bytes, then the code.
        let sent = Array(server.received)
        try #require(sent.count >= 8 && sent[0] == 0x88)
        #expect(Int(sent[6] ^ sent[2]) << 8 | Int(sent[7] ^ sent[3]) == code)
    }

    @Test(arguments: [
        ("429 Too Many Requests\r\nX-Comfy-Error-Type: concurrency_limit_exceeded\r\nRetry-After: 3", 429),
        ("302 Found\r\nLocation: /elsewhere", 302),
    ])
    func refusal_is_read_from_status_and_headers(answer: String, status: Int) async throws {
        let server = try LoopbackServer(.refuse(answer))
        defer { server.stop() }
        let channel = channel(try await server.start())
        let error = await #expect(throws: ComfyError.self) { _ = try await channel.open() }
        guard case .router(let refusal)? = error else {
            Issue.record("expected .router, got \(String(describing: error))")
            return
        }
        #expect(refusal.httpStatus == status)
        #expect(refusal.retryAfter == (status == 429 ? 3 : nil))
        #expect(server.requests.count == 1)
    }

    /// Left to itself, `URLSession` answers a Basic challenge by sending the upgrade again.
    @Test func basic_challenge_sends_one_upgrade() async throws {
        let server = try LoopbackServer(.refuse("401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\""))
        defer { server.stop() }
        let channel = channel(try await server.start())
        let error = await #expect(throws: ComfyError.self) { _ = try await channel.open() }
        guard case .authInvalid? = error else {
            Issue.record("expected .authInvalid, got \(String(describing: error))")
            return
        }
        #expect(server.requests.count == 1)
    }
}
