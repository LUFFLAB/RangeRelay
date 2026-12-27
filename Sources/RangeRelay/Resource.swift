import CryptoKit
import Foundation

/// Identifies one representation. Entity tags alone have meaning only within a resource.
struct Resource: Codable, Equatable, Sendable {
    let identity: String
    let etag: String
    let total: Int64

    private static func identity(request: URL, response: URL) -> String {
        // Keep URL query parameters (including expiring tokens) out of the checkpoint.
        let key = request.absoluteString + "\0" + response.absoluteString
        return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    private static func strongTag(_ tag: String) -> Bool {
        let bytes = tag.utf8
        guard bytes.count >= 2, bytes.first == 0x22, bytes.last == 0x22 else { return false }
        return bytes.dropFirst().dropLast().allSatisfy { $0 == 0x21 || (0x23...0x7E).contains($0) || $0 >= 0x80 }
    }

    static func inspect(_ response: URLResponse, for url: URL) throws -> Resource {
        guard let http = response as? HTTPURLResponse, let resolved = http.url else {
            throw RangeDownloadError.invalidResponse
        }
        guard http.statusCode == 206 else {
            if http.statusCode == 200 { throw RangeDownloadError.unsupportedServer }
            throw RangeDownloadError.httpStatus(http.statusCode)
        }
        guard let tag = http.value(forHTTPHeaderField: "ETag"), strongTag(tag) else {
            throw RangeDownloadError.unsupportedServer
        }
        guard let header = http.value(forHTTPHeaderField: "Content-Range"),
              let total = header.split(separator: "/").last.flatMap({ Int64($0) }),
              total > 0, total < Int64.max else { throw RangeDownloadError.invalidResponse }
        let resource = Resource(identity: identity(request: url, response: resolved), etag: tag, total: total)
        try resource.validate(response, for: url, bytes: 0..<1)
        return resource
    }

    func validate(_ response: URLResponse, for url: URL, bytes: Range<Int64>) throws {
        guard let http = response as? HTTPURLResponse, let resolved = http.url else {
            throw RangeDownloadError.invalidResponse
        }
        guard http.statusCode == 206 else {
            if http.statusCode == 412 { throw RangeDownloadError.sourceChanged }
            if http.statusCode == 200 { throw RangeDownloadError.invalidResponse }
            throw RangeDownloadError.httpStatus(http.statusCode)
        }
        guard http.value(forHTTPHeaderField: "ETag") == etag,
              Self.identity(request: url, response: resolved) == identity else {
            throw RangeDownloadError.sourceChanged
        }
        let expected = "bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(total)"
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity",
              http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == expected,
              http.expectedContentLength < 0 || http.expectedContentLength == bytes.upperBound - bytes.lowerBound
        else { throw RangeDownloadError.invalidResponse }
    }

    static func request(_ url: URL, bytes: Range<Int64>, etag: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(bytes.lowerBound)-\(bytes.upperBound - 1)", forHTTPHeaderField: "Range")
        // A failed precondition should return 412, not a full body per range.
        request.setValue(etag, forHTTPHeaderField: "If-Match")
        return request
    }
}
