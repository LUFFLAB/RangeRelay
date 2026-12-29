import Foundation

/// The bytes a cancelled or failed download task leaves behind.
///
/// URLSession hands them back only as resume data, which repeats the original URL. The next
/// attempt may use a renewed one, so read the temporary file that the resume data names.
/// The keys are undocumented. If anything looks different, return nil and request the range again.
enum PartialBody {
    static func take(from error: Error?) -> Data? {
        guard let resumeData = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
              let (name, count) = describe(resumeData), let file = locate(name) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard count > 0, let body = try? Data(contentsOf: file, options: .mappedIfSafe),
              Int64(body.count) == count else { return nil }
        return body
    }

    static func describe(_ resumeData: Data) -> (name: String, count: Int64)? {
        guard let archive = try? NSKeyedUnarchiver(forReadingFrom: resumeData) else { return nil }
        defer { archive.finishDecoding() }
        let types = [NSDictionary.self, NSArray.self, NSString.self, NSNumber.self, NSData.self, NSURL.self, NSDate.self]
        guard let info = archive.decodeObject(of: types, forKey: "NSKeyedArchiveRootObjectKey") as? [String: Any],
              let name = info["NSURLSessionResumeInfoTempFileName"] as? String,
              !name.isEmpty, name == (name as NSString).lastPathComponent, name != "..",
              let count = info["NSURLSessionResumeBytesReceived"] as? NSNumber else { return nil }
        return (name, count.int64Value)
    }

    /// Background sessions use a cache folder named after the app. The simulator uses the temporary folder.
    private static func locate(_ name: String) -> URL? {
        let files = FileManager.default
        var folders = [files.temporaryDirectory]
        if let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let downloads = caches.appendingPathComponent("com.apple.nsurlsessiond/Downloads", isDirectory: true)
            folders += (try? files.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)) ?? []
        }
        return folders.map { $0.appendingPathComponent(name) }.first { files.fileExists(atPath: $0.path) }
    }
}
