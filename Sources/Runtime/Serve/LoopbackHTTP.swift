import Foundation

/// HTTP/1.1 request parsing and response building for the app's loopback servers.
public enum LoopbackHTTP {
    public static let maxHead = 16 * 1024
    public static let maxBody = 4 * 1024 * 1024

    public struct Request: Sendable {
        public var method: String
        public var path: String
        /// Names lowercased.
        public var headers: [String: String]
        public var body: Data
    }

    public enum Parsed: Sendable {
        /// `consumed` is how many buffered bytes the request used.
        case complete(Request, consumed: Int)
        case incomplete
        case invalid(Int)
    }

    public static func parse(_ buffered: Data) -> Parsed {
        guard let end = buffered.range(of: Data("\r\n\r\n".utf8)) else {
            return buffered.count > maxHead ? .invalid(400) : .incomplete
        }
        let head = String(decoding: buffered[buffered.startIndex..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3 else { return .invalid(400) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid(400) }
        guard length <= maxBody else { return .invalid(413) }
        let bodyStart = end.upperBound
        guard buffered.endIndex - bodyStart >= length else { return .incomplete }
        let body = buffered[bodyStart..<(bodyStart + length)]
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"
        let request = Request(method: String(parts[0]), path: path, headers: headers, body: Data(body))
        return .complete(request, consumed: bodyStart + length - buffered.startIndex)
    }

    public static func response(status: Int, contentType: String = "text/plain; charset=utf-8",
                                extraHeaders: [String] = [], body: Data = Data()) -> Data {
        var head = "HTTP/1.1 \(status) \(reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for header in extraHeaders { head += header + "\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        default: "Error"
        }
    }
}
