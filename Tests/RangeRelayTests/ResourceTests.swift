import Foundation
import XCTest
@testable import RangeRelay

final class ResourceTests: XCTestCase {
    private let url = URL(string: "https://example.org/map?expires=12345")!

    private func response(
        _ status: Int = 206, url target: URL? = nil, range: String = "bytes 0-0/16",
        tag: String? = "\"one\"", length: Int? = 1, encoding: String? = nil
    ) throws -> HTTPURLResponse {
        var headers = ["Content-Range": range]
        headers["ETag"] = tag
        headers["Content-Length"] = length.map(String.init)
        headers["Content-Encoding"] = encoding
        return try XCTUnwrap(HTTPURLResponse(url: target ?? url, statusCode: status,
                                             httpVersion: "HTTP/1.1", headerFields: headers))
    }

    private func expect(_ error: RangeDownloadError, _ operation: () throws -> Void) {
        XCTAssertThrowsError(try operation()) {
            XCTAssertEqual($0 as? RangeDownloadError, error)
        }
    }

    func testRequestsBindEveryPieceToTheProbedVersion() {
        let probe = Resource.request(url, bytes: 0..<1)
        XCTAssertEqual(probe.value(forHTTPHeaderField: "Range"), "bytes=0-0")
        XCTAssertNil(probe.value(forHTTPHeaderField: "If-Match"))
        let piece = Resource.request(url, bytes: 4..<10, etag: "\"one\"")
        XCTAssertEqual(piece.value(forHTTPHeaderField: "Range"), "bytes=4-9")
        XCTAssertEqual(piece.value(forHTTPHeaderField: "If-Match"), "\"one\"")
        XCTAssertEqual(piece.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    }

    func testProbeRequiresPartialResponseAndStrongValidator() throws {
        for tag in [nil, "W/\"one\"", "one", "\"", "\"one\", \"two\"", "\"has space\""] {
            expect(.unsupportedServer) { _ = try Resource.inspect(response(tag: tag), for: url) }
        }
        expect(.unsupportedServer) { _ = try Resource.inspect(response(200), for: url) }
        expect(.httpStatus(404)) { _ = try Resource.inspect(response(404), for: url) }
        for range in ["bytes 0-1/16", "bytes 0-0/*", "bytes 0-0/0", "bytes 0-0/9223372036854775807"] {
            expect(.invalidResponse) { _ = try Resource.inspect(response(range: range), for: url) }
        }
    }

    func testPieceChecksBoundsSizeAndEncoding() throws {
        let resource = try Resource.inspect(response(), for: url)
        let good = try response(range: "bytes 3-7/16", length: 5)
        XCTAssertNoThrow(try resource.validate(good, for: url, bytes: 3..<8))
        let wrong = [
            try response(range: "bytes 2-6/16", length: 5),
            try response(range: "bytes 3-7/32", length: 5),
            try response(range: "bytes 3-7/16", length: 6),
            try response(range: "bytes 3-7/16", length: 5, encoding: "gzip"),
            try response(200, range: "bytes 3-7/16", length: 5)
        ]
        for item in wrong {
            expect(.invalidResponse) { try resource.validate(item, for: url, bytes: 3..<8) }
        }
        expect(.sourceChanged) { try resource.validate(response(412), for: url, bytes: 0..<1) }
        expect(.sourceChanged) { try resource.validate(response(tag: "\"two\""), for: url, bytes: 0..<1) }
    }

    func testIdenticalTagsCannotMixURLsOrRedirectTargets() throws {
        let other = URL(string: "https://example.org/other")!
        let original = try Resource.inspect(response(), for: url)
        let redirected = try Resource.inspect(response(url: other), for: url)
        XCTAssertNotEqual(original, redirected)
        XCTAssertNotEqual(try Resource.inspect(response(url: other), for: other), redirected)
        expect(.sourceChanged) { try original.validate(response(url: other), for: url, bytes: 0..<1) }
        let json = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
        XCTAssertFalse(json.contains("expires"))
        XCTAssertFalse(json.contains("example.org"))
    }
}
