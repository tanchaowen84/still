import Foundation
import Network

struct AuthorizationCode {
    let code: String
    let clientID: String?
    let redirect: String
}

@MainActor
final class OAuthCallback {
    private let listener: NWListener
    private let state: String
    private var waiting: CheckedContinuation<AuthorizationCode, Error>?
    private var timeout: Task<Void, Never>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var redirect: String?

    init(state: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.state = state
    }

    func receive(open: @escaping (String) -> Bool) async throws -> AuthorizationCode {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                waiting = continuation
                listener.stateUpdateHandler = { [weak self] update in
                    Task { @MainActor in self?.update(update, open: open) }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self, self.waiting != nil else { connection.cancel(); return }
                        self.connections[ObjectIdentifier(connection)] = connection
                        connection.start(queue: .main)
                        self.read(connection, buffer: Data())
                    }
                }
                listener.start(queue: .main)
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(180)) } catch { return }
                    self?.finish(.failure(StillError("ChatGPT 登录已超时，请重试。")))
                }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }

    private func update(_ update: NWListener.State, open: (String) -> Bool) {
        guard waiting != nil else { return }
        switch update {
        case .ready:
            guard redirect == nil, let port = listener.port?.rawValue else { return }
            let address = "http://127.0.0.1:\(port)/auth/callback"
            redirect = address
            if !open(address) { finish(.failure(StillError("无法打开 ChatGPT 登录页面。"))) }
        case .failed:
            finish(.failure(StillError("无法启动本机的 ChatGPT 授权回调。")))
        default: break
        }
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, complete, error in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                let data = buffer + (bytes ?? Data())
                if data.count > 8192 || error != nil {
                    self.respond(connection, status: "400 Bad Request", body: "Still")
                } else if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                    self.handle(connection, header: String(decoding: data[..<end.lowerBound], as: UTF8.self))
                } else if complete {
                    self.drop(connection)
                } else {
                    self.read(connection, buffer: data)
                }
            }
        }
    }

    private func handle(_ connection: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let request = lines.first?.split(separator: " ") ?? []
        guard let redirect, let port = listener.port?.rawValue,
              request.count == 3, request[0] == "GET", request[1].hasPrefix("/auth/callback?"),
              lines.dropFirst().contains(where: { $0.lowercased() == "host: 127.0.0.1:\(port)" }),
              let url = URLComponents(string: String(request[1])), url.path == "/auth/callback" else {
            respond(connection, status: "404 Not Found", body: "Still")
            return
        }
        func parameter(_ name: String) -> String? {
            let matches = url.queryItems?.filter { $0.name == name } ?? []
            guard matches.count == 1 else { return nil }
            return matches.first?.value
        }
        guard waiting != nil, parameter("state") == state else {
            respond(connection, status: "400 Bad Request", body: "Still · 此授权请求已失效。")
            return
        }
        let result: Result<AuthorizationCode, Error>
        if parameter("error") != nil {
            result = .failure(StillError("ChatGPT 授权已取消。"))
        } else if let code = parameter("code"), !code.isEmpty {
            result = .success(AuthorizationCode(code: code, clientID: parameter("client_id"), redirect: redirect))
        } else {
            result = .failure(StillError("ChatGPT 授权返回不完整，请重试。"))
        }
        respond(connection, status: "200 OK", body: "Still · 已收到授权结果，可以返回 App。")
        connections.removeValue(forKey: ObjectIdentifier(connection))
        finish(result)
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let text = "<!doctype html><meta charset=utf-8><meta name=referrer content=no-referrer><title>Still</title><p>\(body)</p>"
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\nConnection: close\r\nContent-Length: \(text.utf8.count)\r\n\r\n"
        connection.send(content: Data((headers + text).utf8), completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                connection.cancel()
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            }
        })
    }

    private func drop(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func finish(_ result: Result<AuthorizationCode, Error>) {
        guard let waiting else { return }
        self.waiting = nil
        timeout?.cancel()
        timeout = nil
        listener.cancel()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        waiting.resume(with: result)
    }
}
