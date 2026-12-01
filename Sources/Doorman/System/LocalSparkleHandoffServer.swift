import DoormanCore
import Foundation
import Network
import Security

/// 仅绑定 127.0.0.1 的一次性本地 HTTP 交接服务：
/// 在用户确认安装并完成安装前联网复查后，把已预下载且通过 Ed25519 验签的本地完整 DMG
/// 以标准 Sparkle Appcast + Enclosure 形式交给 `SPUUpdater` 本地消费，避免二次公网下载，
/// 同时完整复用 Sparkle 的 Ed25519 二次验签、DMG 解压、Bundle ID/代码签名核对、提权、原子替换与重启流程。
final class LocalSparkleHandoffServer: @unchecked Sendable {
    enum ServerError: Error {
        case failedToStart(String)
        case missingArchive
    }

    private let target: UpdateTarget
    private let archiveURL: URL
    private let archiveSize: UInt64
    private let token: String
    private let queue = DispatchQueue(label: "dev.doorman.update.handoff", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var isStopped = false

    private(set) var port: UInt16 = 0

    var appcastURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(token)/appcast.xml")!
    }

    var archiveServeURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(token)/\(archiveFileName)")!
    }

    private var archiveFileName: String {
        let name = archiveURL.lastPathComponent
        return name.isEmpty ? "Doorman.dmg" : name
    }

    init(target: UpdateTarget, archiveURL: URL) throws {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: archiveURL.path),
            let size = attrs[.size] as? NSNumber
        else {
            throw ServerError.missingArchive
        }
        self.target = target
        self.archiveURL = archiveURL
        self.archiveSize = size.uint64Value
        self.token = Self.randomTokenHex(byteCount: 24)
    }

    func start() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw ServerError.failedToStart(error.localizedDescription)
        }

        lock.withLock {
            self.listener = listener
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = ResumeOnce()
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue, assigned > 0 {
                        self.port = assigned
                        resumed.run { continuation.resume(returning: ()) }
                    } else {
                        resumed.run { continuation.resume(throwing: ServerError.failedToStart("No ephemeral port assigned")) }
                    }
                case .failed(let error):
                    resumed.run { continuation.resume(throwing: ServerError.failedToStart(error.localizedDescription)) }
                case .cancelled:
                    resumed.run { continuation.resume(throwing: ServerError.failedToStart("Listener cancelled")) }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleNewConnection(connection)
            }

            listener.start(queue: queue)
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        let currentListener = listener
        listener = nil
        let connections = Array(activeConnections.values)
        activeConnections.removeAll()
        lock.unlock()

        currentListener?.cancel()
        for connection in connections {
            connection.cancel()
        }
    }

    deinit {
        stop()
    }

    // MARK: - HTTP 处理

    private func handleNewConnection(_ connection: NWConnection) {
        lock.lock()
        if isStopped {
            lock.unlock()
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.readRequest(on: connection, buffer: Data())
            case .failed, .cancelled:
                self?.removeConnection(id)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        lock.lock()
        activeConnections.removeValue(forKey: id)
        lock.unlock()
    }

    private func readRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            if accumulated.count > 16_384 {
                self.sendSimpleResponse(on: connection, status: "400 Bad Request", contentType: "text/plain", body: Data())
                return
            }
            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerEnd.lowerBound]
                self.routeRequest(headerData: headerData, on: connection)
            } else if isComplete {
                connection.cancel()
            } else {
                self.readRequest(on: connection, buffer: accumulated)
            }
        }
    }

    private func routeRequest(headerData: Data, on connection: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8),
            let requestLine = headerText.split(separator: "\r\n", maxSplits: 1).first
        else {
            sendSimpleResponse(on: connection, status: "400 Bad Request", contentType: "text/plain", body: Data())
            return
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(on: connection, status: "400 Bad Request", contentType: "text/plain", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(on: connection, status: "405 Method Not Allowed", contentType: "text/plain", body: Data())
            return
        }

        let isHead = (method == "HEAD")
        if path == "/\(token)/appcast.xml" {
            let xml = Data(buildAppcastXML().utf8)
            sendSimpleResponse(
                on: connection,
                status: "200 OK",
                contentType: "application/xml; charset=utf-8",
                body: isHead ? Data() : xml,
                contentLengthOverride: UInt64(xml.count)
            )
            return
        }

        if path == "/\(token)/\(archiveFileName)" {
            streamArchive(on: connection, headOnly: isHead)
            return
        }

        sendSimpleResponse(on: connection, status: "404 Not Found", contentType: "text/plain", body: Data())
    }

    private func sendSimpleResponse(
        on connection: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        contentLengthOverride: UInt64? = nil
    ) {
        let length = contentLengthOverride ?? UInt64(body.count)
        let header =
            "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(length)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(
            content: payload,
            completion: .contentProcessed { _ in
                connection.cancel()
            })
    }

    private func streamArchive(on connection: NWConnection, headOnly: Bool) {
        let header =
            "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Length: \(archiveSize)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        let headerData = Data(header.utf8)

        if headOnly {
            connection.send(
                content: headerData,
                completion: .contentProcessed { _ in
                    connection.cancel()
                })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: archiveURL) else {
            sendSimpleResponse(on: connection, status: "404 Not Found", contentType: "text/plain", body: Data())
            return
        }

        connection.send(
            content: headerData,
            completion: .contentProcessed { [weak self] error in
                if error != nil {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                self?.sendNextChunk(from: handle, on: connection)
            })
    }

    private func sendNextChunk(from handle: FileHandle, on connection: NWConnection) {
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: 65_536) ?? Data()
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }
        if chunk.isEmpty {
            try? handle.close()
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in
                    connection.cancel()
                })
            return
        }
        connection.send(
            content: chunk,
            completion: .contentProcessed { [weak self] error in
                if error != nil {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                self?.sendNextChunk(from: handle, on: connection)
            })
    }

    func buildAppcastXML() -> String {
        let minOSLine: String
        if let minOS = target.minimumSystemVersion, !minOS.isEmpty {
            minOSLine = "      <sparkle:minimumSystemVersion>\(Self.escapeXML(minOS))</sparkle:minimumSystemVersion>\n"
        } else {
            minOSLine = ""
        }
        let maxOSLine: String
        if let maxOS = target.maximumSystemVersion, !maxOS.isEmpty {
            maxOSLine = "      <sparkle:maximumSystemVersion>\(Self.escapeXML(maxOS))</sparkle:maximumSystemVersion>\n"
        } else {
            maxOSLine = ""
        }
        let title = target.title ?? "Doorman \(target.displayVersion)"
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>Doorman</title>
                <item>
                  <title>\(Self.escapeXML(title))</title>
                  <sparkle:version>\(Self.escapeXML(target.version))</sparkle:version>
                  <sparkle:shortVersionString>\(Self.escapeXML(target.shortVersion))</sparkle:shortVersionString>
            \(minOSLine)\(maxOSLine)      <enclosure url="\(Self.escapeXML(archiveServeURL.absoluteString))" length="\(archiveSize)" sparkle:edSignature="\(Self.escapeXML(target.edSignature))" type="application/octet-stream"/>
                </item>
              </channel>
            </rss>
            """
    }

    private static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func randomTokenHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didRun = false

    func run(_ body: () -> Void) {
        lock.lock()
        let shouldRun = !didRun
        didRun = true
        lock.unlock()
        if shouldRun {
            body()
        }
    }
}
