import Foundation

public struct HTTPRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    /// Header names are lower-cased.
    public var headers: [String: String]
    public var body: Data

    /// True unless the client asked for the connection to be closed.
    public var wantsKeepAlive: Bool {
        headers["connection"]?.lowercased() != "close"
    }

    public init(
        method: String,
        path: String,
        query: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

public enum HTTPParseResult: Equatable, Sendable {
    /// More bytes are needed.
    case incomplete
    /// A whole request, and how many bytes of the buffer it used.
    case complete(HTTPRequest, consumed: Int)
    case invalid(String)
}

public enum HTTPParser {
    public static let maxHeaderBytes = 16 * 1024

    /// Parse one HTTP/1.x request from the bytes received so far.
    public static func parse(_ buffer: Data, maxBodyBytes: Int = 64 * 1024) -> HTTPParseResult {
        let terminator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: terminator) else {
            return buffer.count > maxHeaderBytes ? .invalid("request header too large") : .incomplete
        }
        guard headerEnd.lowerBound - buffer.startIndex <= maxHeaderBytes else {
            return .invalid("request header too large")
        }
        guard let head = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid("request header is not UTF-8")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .invalid("malformed request line")
        }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid("malformed header line")
            }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        var bodyLength = 0
        if let declared = headers["content-length"] {
            guard let length = Int(declared), length >= 0 else {
                return .invalid("bad Content-Length")
            }
            guard length <= maxBodyBytes else {
                return .invalid("request body too large")
            }
            bodyLength = length
        } else if headers["transfer-encoding"] != nil {
            return .invalid("chunked request bodies are not supported")
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.endIndex - bodyStart >= bodyLength else {
            return .incomplete
        }
        let (path, query) = splitTarget(String(requestLine[1]))
        return .complete(
            HTTPRequest(
                method: String(requestLine[0]).uppercased(),
                path: path,
                query: query,
                headers: headers,
                body: Data(buffer[bodyStart..<(bodyStart + bodyLength)])
            ),
            consumed: bodyStart + bodyLength - buffer.startIndex
        )
    }

    static func splitTarget(_ target: String) -> (path: String, query: [String: String]) {
        guard let mark = target.firstIndex(of: "?") else {
            return (target, [:])
        }
        var query: [String: String] = [:]
        for pair in target[target.index(after: mark)...].split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let raw = parts.count > 1 ? String(parts[1]) : ""
            query[name] = raw.removingPercentEncoding ?? raw
        }
        return (String(target[target.startIndex..<mark]), query)
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(_ body: Data, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    public static func text(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    /// An error the caller can show as it is: `{"error": "..."}`.
    public static func error(_ message: String, status: Int) -> HTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message], options: [.sortedKeys])) ?? Data()
        return .json(body, status: status)
    }

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 422: return "Unprocessable Entity"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    /// The bytes to put on the wire.
    public func serialized(keepAlive: Bool = false) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reasonPhrase(status))\r\n"
        var all = headers
        all["Content-Length"] = String(body.count)
        all["Connection"] = keepAlive ? "keep-alive" : "close"
        // Frames must never be reused from a cache.
        all["Cache-Control"] = "no-store"
        for name in all.keys.sorted() {
            head += "\(name): \(all[name] ?? "")\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }
}
