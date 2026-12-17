import Foundation

/// Writes and reads `<project>/.stillframe/camera-capabilities.json`.
/// Pretty-printed, sorted keys, ISO 8601 dates, written atomically (temp file + rename).
public enum CapabilityReportWriter {
    public static let directoryName = ".stillframe"
    public static let fileName = "camera-capabilities.json"

    public static func fileURL(forProject root: URL) -> URL {
        root.appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    public static func encode(_ report: CapabilityReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(report)
        data.append(0x0A) // trailing newline
        return data
    }

    public static func write(_ report: CapabilityReport, toProject root: URL) throws {
        let url = fileURL(forProject: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try encode(report).write(to: url, options: [.atomic])
    }

    public static func read(fromProject root: URL) throws -> CapabilityReport {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CapabilityReport.self, from: Data(contentsOf: fileURL(forProject: root)))
    }
}
