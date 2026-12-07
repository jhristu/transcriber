import Foundation
import Network

enum ChatGPTCallback {
    static let path = "/auth/callback"

    enum Event {
        case ready(URL)
        case reply([String: String])
    }

    static func listen(state: String) throws -> (NWListener, AsyncThrowingStream<Event, Error>) {
        let parameters = NWParameters.tcp
        let host = NWEndpoint.Host("127.0.0.1")
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "meeting-transcriber.sign-in")
        let events = AsyncThrowingStream<Event, Error> { continuation in
            let timeout = DispatchWorkItem {
                continuation.finish(throwing: MeetingError.message("ChatGPT sign-in timed out. Try again from Setup."))
            }
            queue.asyncAfter(deadline: .now() + .seconds(180), execute: timeout)
            continuation.onTermination = { [weak listener] _ in
                timeout.cancel()
                listener?.cancel()
            }
            listener.stateUpdateHandler = { [weak listener] status in
                switch status {
                case .ready:
                    if let port = listener?.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") {
                        continuation.yield(.ready(url))
                    }
                case .failed(let error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish()
                default: break
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + .seconds(5)) { [weak connection] in connection?.cancel() }
                receive(connection, state: state) { reply in
                    continuation.yield(.reply(reply))
                    continuation.finish()
                }
            }
            listener.start(queue: queue)
        }
        return (listener, events)
    }

    private static func receive(_ connection: NWConnection, buffer: Data = Data(), state: String,
                                reply: @escaping ([String: String]) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, complete, error in
            let incoming = buffer + (data ?? Data())
            guard incoming.count <= 16_384, error == nil else { connection.cancel(); return }
            guard let end = incoming.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { receive(connection, buffer: incoming, state: state, reply: reply) }
                return
            }
            let request = String(decoding: incoming[..<end.lowerBound], as: UTF8.self)
            let firstLine = request.components(separatedBy: "\r\n")[0].split(separator: " ")
            let callback = firstLine.count == 3 && firstLine[0] == "GET"
                ? try? parse(target: String(firstLine[1]), state: state) : nil
            let status = callback == nil ? "400 Bad Request" : "200 OK"
            let message = callback == nil ? "This sign-in callback was not accepted."
                : "Return to Meeting Transcriber to finish signing in. You can close this tab."
            let response = """
            HTTP/1.1 \(status)\r
            Content-Type: text/plain; charset=utf-8\r
            Cache-Control: no-store\r
            Referrer-Policy: no-referrer\r
            Connection: close\r
            Content-Length: \(message.utf8.count)\r
            \r
            \(message)
            """
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
                if let callback { reply(callback) }
            })
        }
    }

    static func parse(target: String, state: String) throws -> [String: String] {
        let invalid = MeetingError.message("ChatGPT returned an invalid sign-in callback.")
        guard let url = URLComponents(string: target), url.scheme == nil, url.host == nil,
              url.path == path, url.fragment == nil else { throw invalid }
        var result: [String: String] = [:]
        for item in url.queryItems ?? [] {
            guard let value = item.value, result.updateValue(value, forKey: item.name) == nil else { throw invalid }
        }
        guard result["state"] == state, result["error"] != nil || result["code"]?.isEmpty == false else { throw invalid }
        return result
    }
}
