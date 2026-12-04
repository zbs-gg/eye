import Foundation

struct CallConversationAudioSnapshot: Sendable {
    let callID: Int64
    let mediaGeneration: Int
    let durationSeconds: Double
    let microphone: [CallPlaybackChunk]
    let system: [CallPlaybackChunk]
}

enum CallConversationAudioError: LocalizedError {
    case invalidRange, invalidPCM, noAudio, changedRecording
    var errorDescription: String? {
        switch self {
        case .invalidRange: String(localized: "Choose a valid audio range.")
        case .invalidPCM: String(localized: "A recorded audio file is missing or incomplete.")
        case .noAudio: String(localized: "This range has no recorded audio on the selected source.")
        case .changedRecording: String(localized: "The recording changed. Open it again before exporting.")
        }
    }
}

/// Random-access, bounded PCM reader shared by transport and export. Each source's chunks are
/// already positioned on the Call clock by the query service; silence is retained across gaps.
struct CallConversationAudioReader: Sendable {
    let snapshot: CallConversationAudioSnapshot
    let root: SecureCallSpoolRoot
    static let sampleRate = 16_000
    static let maximumBlockSamples = 32_000

    func hasAudio(in range: ClosedRange<Double>, source: CallConversationSource) -> Bool {
        let a = Int64(range.lowerBound * 16_000), b = Int64(range.upperBound * 16_000)
        return (source.includes(.me) ? snapshot.microphone : []).contains { $0.endSample > a && $0.startSample < b }
            || (source.includes(.system) ? snapshot.system : []).contains { $0.endSample > a && $0.startSample < b }
    }

    func read(startSample: Int64, count: Int, source: CallConversationSource) throws -> Data {
        guard startSample >= 0, count > 0, count <= Self.maximumBlockSamples else {
            throw CallConversationAudioError.invalidRange
        }
        var mix = [Int32](repeating: 0, count: count)
        var contributors = [UInt8](repeating: 0, count: count)
        for chunks in [source.includes(.me) ? snapshot.microphone : [], source.includes(.system) ? snapshot.system : []] {
            var sourceCursor = startSample
            for chunk in chunks {
                let lower = max(startSample, chunk.startSample, sourceCursor)
                let upper = min(startSample + Int64(count), chunk.endSample)
                guard lower < upper else { continue }
                let offset = (lower - chunk.startSample) * 2
                let byteCount = Int(upper - lower) * 2
                guard offset >= 0, offset + Int64(byteCount) <= chunk.bytes else {
                    throw CallConversationAudioError.invalidPCM
                }
                let data = try root.readRange(relativePath: chunk.relativePath, offset: offset, byteCount: byteCount)
                guard data.count == byteCount else { throw CallConversationAudioError.invalidPCM }
                let destination = Int(lower - startSample)
                data.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    for index in 0..<(byteCount / 2) {
                        let bits = UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
                        mix[destination + index] += Int32(Int16(bitPattern: bits))
                        contributors[destination + index] += 1
                    }
                }
                sourceCursor = upper
            }
        }
        var result = Data(capacity: count * 2)
        for i in 0..<count {
            var sample = Int16(clamping: mix[i] / Int32(max(1, contributors[i]))).littleEndian
            withUnsafeBytes(of: &sample) { result.append(contentsOf: $0) }
        }
        return result
    }

    /// Writes only to a new staging file. The caller rechecks the media generation before publishing.
    func writeWAV(to url: URL, range: ClosedRange<Double>, source: CallConversationSource) throws {
        guard range.lowerBound.isFinite, range.upperBound.isFinite,
              range.lowerBound >= 0, range.upperBound <= snapshot.durationSeconds + 0.001,
              range.upperBound > range.lowerBound, hasAudio(in: range, source: source) else {
            throw CallConversationAudioError.noAudio
        }
        let start = Int64(range.lowerBound * 16_000), end = Int64(range.upperBound * 16_000)
        guard end > start, end - start <= Int64((UInt32.max - 36) / 2) else {
            throw CallConversationAudioError.invalidRange
        }
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let file = try FileHandle(forWritingTo: url)
        var completed = false
        defer { try? file.close(); if !completed { try? FileManager.default.removeItem(at: url) } }
        try file.write(contentsOf: Self.wavHeader(sampleCount: UInt32(end - start)))
        var cursor = start
        while cursor < end {
            try Task.checkCancellation()
            let count = Int(min(Int64(Self.maximumBlockSamples), end - cursor))
            try file.write(contentsOf: read(startSample: cursor, count: count, source: source))
            cursor += Int64(count)
        }
        try file.synchronize()
        try Task.checkCancellation()
        completed = true
    }

    static func wavHeader(sampleCount: UInt32) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        append(UInt32(36) + sampleCount * 2); data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(16_000)); append(UInt32(32_000)); append(UInt16(2)); append(UInt16(16))
        data.append(Data("data".utf8)); append(sampleCount * 2)
        return data
    }
}
