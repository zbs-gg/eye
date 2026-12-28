import Foundation

/// Pure token-shape bucketing and masked mean-pooling helpers for `multilingual-e5-small`.
///
/// Running `CoreML.MLTensor` with arbitrary sequence lengths `1..512` causes CoreML/MPSGraph
/// to compile and retain separate execution plans and intermediate `IOSurface` pools for
/// every distinct `[1, seqLen]` encountered. Right-padding to 5 fixed bucket lengths with an
/// explicit `1/0` attention mask caps graph variants to 5 while keeping transformer hidden
/// states and masked mean-pooled embeddings mathematically identical to unpadded execution.
enum EmbeddingTokenBucketing {
    static let maxTokens = 512
    static let buckets: [Int] = [32, 64, 128, 256, 512]

    struct BucketedInput: Sendable, Equatable {
        let paddedTokens: [Int32]
        let attentionMask: [Float]
        let realTokenCount: Int
        let bucketLength: Int
    }

    static func bucketLength(for tokenCount: Int) -> Int {
        let clamped = min(max(1, tokenCount), maxTokens)
        return buckets.first(where: { $0 >= clamped }) ?? maxTokens
    }

    static func prepare(
        tokens: [Int32],
        padTokenID: Int32 = 1
    ) -> BucketedInput? {
        guard !tokens.isEmpty else { return nil }
        let realCount = min(tokens.count, maxTokens)
        let bucketLen = bucketLength(for: realCount)
        let padCount = bucketLen - realCount

        var paddedTokens: [Int32] = []
        paddedTokens.reserveCapacity(bucketLen)
        paddedTokens.append(contentsOf: tokens.prefix(realCount))
        if padCount > 0 {
            paddedTokens.append(contentsOf: repeatElement(padTokenID, count: padCount))
        }

        var attentionMask: [Float] = []
        attentionMask.reserveCapacity(bucketLen)
        attentionMask.append(contentsOf: repeatElement(Float(1.0), count: realCount))
        if padCount > 0 {
            attentionMask.append(contentsOf: repeatElement(Float(0.0), count: padCount))
        }

        return BucketedInput(
            paddedTokens: paddedTokens,
            attentionMask: attentionMask,
            realTokenCount: realCount,
            bucketLength: bucketLen
        )
    }

    /// Converts the masked token sum (`sum_{i < realTokenCount} hidden[i]`) into a mean-pooled,
    /// L2-normalized vector of `expectedDim`.
    static func normalizeMeanFromMaskedSum(
        _ summedScalars: [Float],
        realTokenCount: Int,
        expectedDim: Int
    ) -> [Float]? {
        guard summedScalars.count == expectedDim, realTokenCount > 0 else { return nil }
        let invCount = 1.0 / Float(realTokenCount)
        var vector = [Float](repeating: 0, count: expectedDim)
        var normSquared: Float = 0
        for i in 0..<expectedDim {
            let meanVal = summedScalars[i] * invCount
            guard meanVal.isFinite else { return nil }
            vector[i] = meanVal
            normSquared += meanVal * meanVal
        }
        let norm = normSquared.squareRoot()
        if norm > 1e-6 {
            let invNorm = 1.0 / norm
            for i in 0..<expectedDim {
                vector[i] *= invNorm
            }
        }
        return vector
    }
}
