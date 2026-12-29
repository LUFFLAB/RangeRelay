import Foundation
@testable import RangeRelay
import XCTest

final class PartialBodyTests: XCTestCase {
    private func resumeData(name: String, count: Int64) throws -> Data {
        let archive = NSKeyedArchiver(requiringSecureCoding: true)
        archive.encode([
            "NSURLSessionResumeInfoTempFileName": name, "NSURLSessionResumeBytesReceived": NSNumber(value: count)
        ] as NSDictionary, forKey: "NSKeyedArchiveRootObjectKey")
        archive.finishEncoding()
        return archive.encodedData
    }

    private func error(_ data: Data?) -> Error {
        URLError(.cancelled, userInfo: data.map { [NSURLSessionDownloadTaskResumeData: $0] } ?? [:])
    }

    func testTakesTheNamedFileOnce() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PartialBody-\(UUID().uuidString).tmp")
        let bytes = Data((0..<64).map { UInt8($0) })
        try bytes.write(to: file)
        let error = try error(resumeData(name: file.lastPathComponent, count: 64))
        XCTAssertEqual(PartialBody.take(from: error), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(PartialBody.take(from: error))
    }

    func testRejectsAFileWithAnotherLength() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PartialBody-\(UUID().uuidString).tmp")
        try Data(count: 63).write(to: file)
        XCTAssertNil(try PartialBody.take(from: error(resumeData(name: file.lastPathComponent, count: 64))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRejectsUnfamiliarResumeData() throws {
        XCTAssertNil(PartialBody.take(from: nil))
        XCTAssertNil(PartialBody.take(from: error(nil)))
        XCTAssertNil(PartialBody.take(from: error(Data("resume".utf8))))
        for name in ["", "..", "../payload", "/etc/hosts"] {
            XCTAssertNil(try PartialBody.describe(resumeData(name: name, count: 1)), name)
        }
    }
}
