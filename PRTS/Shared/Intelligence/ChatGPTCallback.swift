import Foundation
import Network

enum ChatGPTCallback {
    // A TCP read may end in the middle of the authorization code.
    nonisolated private static func receive(
        _ connection: NWConnection,
        buffer: Data,
        events: AsyncThrowingStream<String, Error>.Continuation
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            guard let data, !data.isEmpty, buffer.count + data.count <= 32768 else {
                connection.cancel()
                return
            }
            let bytes = buffer + data
            guard let end = bytes.firstIndex(of: 10) else {
                receive(connection, buffer: bytes, events: events)
                return
            }
            let line = String(decoding: bytes[..<end], as: UTF8.self)
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?") else {
                connection.cancel()
                return
            }
            let response =
                "HTTP/1.1 204 No Content\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(
                content: Data(response.utf8),
                completion: .contentProcessed { _ in connection.cancel() }
            )
            events.yield(String(parts[1]))
        }
    }

    static func authorize(client: String?, open: (URL) -> Void) async throws -> (
        ChatGPTAuthorization, String
    ) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let events = AsyncThrowingStream<String, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: events.continuation.yield("")
            case .failed(let error): events.continuation.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            Self.receive(connection, buffer: Data(), events: events.continuation)
        }
        listener.start(queue: .main)
        var attempt: ChatGPTAuthorization?
        for try await target in events.stream {
            try Task.checkCancellation()
            if target.isEmpty, let port = listener.port {
                let auth = ChatGPTAuthorization(
                    port: port.rawValue,
                    client: client
                )
                attempt = auth
                open(auth.url())
            } else if let attempt {
                return (attempt, target)
            }
        }
        throw CancellationError()
    }
}
