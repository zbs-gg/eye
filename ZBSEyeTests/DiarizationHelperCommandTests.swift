import Foundation
import XCTest

final class DiarizationHelperCommandTests: XCTestCase {
    func testPCMSourceReadsChunksAndZeroFillsHonestGaps() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiarizationPCMTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let firstURL = root.appendingPathComponent("first.pcm")
        let secondURL = root.appendingPathComponent("second.pcm")
        try pcm([Int16.min, -16_384, 0, 16_384]).write(to: firstURL)
        try pcm([8_192, Int16.max]).write(to: secondURL)

        let source = try DiarizationPCMSampleSource(
            root: root,
            ranges: [
                .init(
                    source: .system,
                    relativePath: "first.pcm",
                    offsetBytes: 0,
                    lengthBytes: 8,
                    sampleRate: 16_000,
                    startSample: 0
                ),
                .init(
                    source: .system,
                    relativePath: "second.pcm",
                    offsetBytes: 0,
                    lengthBytes: 4,
                    sampleRate: 16_000,
                    startSample: 6
                ),
            ]
        )
        XCTAssertEqual(source.sampleCount, 8)

        var actual = [Float](repeating: -9, count: 8)
        try actual.withUnsafeMutableBufferPointer { buffer in
            try source.copySamples(into: buffer.baseAddress!, offset: 0, count: buffer.count)
        }
        XCTAssertEqual(actual[0], -1, accuracy: 0.0001)
        XCTAssertEqual(actual[1], -0.5, accuracy: 0.0001)
        XCTAssertEqual(actual[2], 0, accuracy: 0.0001)
        XCTAssertEqual(actual[3], 0.5, accuracy: 0.0001)
        XCTAssertEqual(actual[4], 0, accuracy: 0.0001)
        XCTAssertEqual(actual[5], 0, accuracy: 0.0001)
        XCTAssertEqual(actual[6], 0.25, accuracy: 0.0001)
        XCTAssertEqual(actual[7], Float(Int16.max) / 32_768, accuracy: 0.0001)
    }

    func testResultContractContainsNoVoiceprintOrEmbeddingPayload() throws {
        let result = DiarizationHelperResult(
            formatVersion: 1,
            jobID: UUID().uuidString.lowercased(),
            callID: 7,
            callGeneration: 2,
            packageVersion: "0.15.5",
            modelRevision: "revision",
            segments: [
                .init(
                    source: .system,
                    clusterKey: "system:S1",
                    startSeconds: 1,
                    endSeconds: 2,
                    quality: 0.9
                ),
            ]
        )

        let encoded = try JSONEncoder().encode(result)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("embedding"))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("voiceprint"))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("fingerprint"))
        XCTAssertTrue(json.contains("system:S1"))
    }

    func testPCMSourceRejectsOverlappingRanges() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiarizationPCMTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try pcm([1, 2, 3, 4]).write(to: root.appendingPathComponent("audio.pcm"))

        XCTAssertThrowsError(try DiarizationPCMSampleSource(
            root: root,
            ranges: [
                .init(
                    source: .me,
                    relativePath: "audio.pcm",
                    offsetBytes: 0,
                    lengthBytes: 8,
                    sampleRate: 16_000,
                    startSample: 0
                ),
                .init(
                    source: .me,
                    relativePath: "audio.pcm",
                    offsetBytes: 0,
                    lengthBytes: 4,
                    sampleRate: 16_000,
                    startSample: 3
                ),
            ]
        ))
    }

    func testPCMSourceHandlesMoreThan350ChunksWithoutExhaustingFileDescriptors() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiarizationFDTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let chunkCount = 350
        var ranges: [DiarizationHelperAudioRange] = []
        ranges.reserveCapacity(chunkCount)
        for index in 0..<chunkCount {
            let name = String(format: "chunk-%04d.pcm", index)
            let sampleValue = Int16(truncatingIfNeeded: (index % 100) * 100)
            try pcm([sampleValue, sampleValue, sampleValue, sampleValue])
                .write(to: root.appendingPathComponent(name))
            ranges.append(DiarizationHelperAudioRange(
                source: .system,
                relativePath: name,
                offsetBytes: 0,
                lengthBytes: 8,
                sampleRate: 16_000,
                startSample: Int64(index * 4)
            ))
        }

        // Default macOS RLIMIT_NOFILE is 256; opening 350 chunks must succeed without EMFILE.
        let source = try DiarizationPCMSampleSource(root: root, ranges: ranges)
        XCTAssertEqual(source.sampleCount, chunkCount * 4)

        var tail = [Float](repeating: -1, count: 8)
        try tail.withUnsafeMutableBufferPointer { buffer in
            try source.copySamples(into: buffer.baseAddress!, offset: (chunkCount - 2) * 4, count: 8)
        }
        let expectedFirst = Float(Int16(((chunkCount - 2) % 100) * 100)) / 32_768
        let expectedSecond = Float(Int16(((chunkCount - 1) % 100) * 100)) / 32_768
        XCTAssertEqual(tail[0], expectedFirst, accuracy: 0.0001)
        XCTAssertEqual(tail[4], expectedSecond, accuracy: 0.0001)
    }

    private func pcm(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
