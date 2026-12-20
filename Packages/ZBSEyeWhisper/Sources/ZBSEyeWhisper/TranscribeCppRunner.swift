import CTranscribe
import Foundation

public enum TranscribeCppRunnerError: Error, Sendable, Equatable {
    case backendInitializationFailed(Int32)
    case modelLoadFailed(Int32)
    case inferenceFailed(Int32)
    case sampleCountOverflow
}

/// Direct, synchronous access to the same MIT-licensed transcribe.cpp runtime
/// Handy uses. Eye runs this only inside its own short-lived helper process;
/// Handy.app is never launched and the shared model is never copied.
public final class TranscribeCppSession {
    private let session: OpaquePointer

    public init(modelURL: URL) throws {
        let backendStatus = transcribe_init_backends_default()
        guard backendStatus == TRANSCRIBE_OK else {
            throw TranscribeCppRunnerError.backendInitializationFailed(
                Int32(backendStatus.rawValue)
            )
        }

        var loaded: OpaquePointer?
        let status = modelURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return TRANSCRIBE_ERR_INVALID_ARG }
            return transcribe_open(path, nil, nil, &loaded)
        }
        guard status == TRANSCRIBE_OK, let loaded else {
            throw TranscribeCppRunnerError.modelLoadFailed(Int32(status.rawValue))
        }
        session = loaded
    }

    deinit {
        transcribe_session_free(session)
    }

    public func transcribe(samples: [Float], language: String? = nil) throws -> [WhisperSegment] {
        guard !samples.isEmpty else { return [] }
        guard samples.count <= Int(Int32.max) else {
            throw TranscribeCppRunnerError.sampleCountOverflow
        }
        var parameters = transcribe_run_params()
        transcribe_run_params_init(&parameters)
        parameters.timestamps = TRANSCRIBE_TIMESTAMPS_AUTO
        let normalizedLanguage: String? = {
            guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !raw.isEmpty, raw != "auto", raw != "und" else {
                return nil
            }
            return raw
        }()
        let status: transcribe_status = samples.withUnsafeBufferPointer { buffer in
            if let normalizedLanguage {
                return normalizedLanguage.withCString { cLang in
                    parameters.language = cLang
                    defer { parameters.language = nil }
                    return transcribe_run(session, buffer.baseAddress, Int32(buffer.count), &parameters)
                }
            }
            return transcribe_run(session, buffer.baseAddress, Int32(buffer.count), &parameters)
        }
        guard status == TRANSCRIBE_OK else {
            throw TranscribeCppRunnerError.inferenceFailed(Int32(status.rawValue))
        }
        let durationSeconds = Double(samples.count) / 16_000
        let segmentCount = transcribe_n_segments(session)
        if segmentCount > 0 {
            var segments: [WhisperSegment] = []
            segments.reserveCapacity(Int(segmentCount))
            for index in 0..<segmentCount {
                var row = transcribe_segment()
                transcribe_segment_init(&row)
                guard transcribe_get_segment(session, index, &row) == TRANSCRIBE_OK,
                      let pointer = row.text else { continue }
                let text = String(cString: pointer)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let startSeconds = max(0, Double(row.t0_ms) / 1_000)
                let endSeconds = min(durationSeconds, Double(row.t1_ms) / 1_000)
                guard text.rangeOfCharacter(from: .alphanumerics) != nil,
                      endSeconds > startSeconds else { continue }
                segments.append(
                    WhisperSegment(
                        startSeconds: startSeconds,
                        endSeconds: endSeconds,
                        text: text
                    )
                )
            }
            if !segments.isEmpty { return segments }
        }

        // Text-only is still a valid result for a backend that cannot expose timestamps. Keep
        // the old whole-input fallback so transcription remains available, while capable shared
        // runtimes now return the actual utterance boundaries above.
        guard let pointer = transcribe_full_text(session) else { return [] }
        let text = String(cString: pointer).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .alphanumerics) != nil else { return [] }
        return [
            WhisperSegment(
                startSeconds: 0,
                endSeconds: durationSeconds,
                text: text
            ),
        ]
    }
}

public enum TranscribeCppRuntimeIdentity {
    public static let release = "transcribe.cpp-v0.1.3"
    public static let archiveSHA256 = "b7a3442e2f3552cac1ee71b5e164934dd4db243f6b4b16b1e3e3ed5d1645eefd"
}
