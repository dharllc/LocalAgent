import Foundation

/// Which rows of a Qwen4-Exp n-gram embedding table a run of tokens looks up.
///
/// A Qwen4-Exp model (`model_type` `qwen4_exp`, for example Qwen3.8-Flash-Next) has one or
/// more "PLE" layers that add an embedding of each token's recent context to the residual
/// stream. The context is the token and the one or two before it (a 2-gram and a 3-gram
/// for `ngram_size` 3). Each n-gram is hashed by several heads, and every head has its own
/// slice of one very large table: 16 heads of about 20 million rows each in the released
/// model.
///
/// This type is the arithmetic of that hashing and nothing else, so it can be tested
/// without MLX or weights. It follows `Qwen4ExpNGramEmbedding` in oMLX's reference
/// implementation (Apache-2.0), which is the only published one; the constants and the
/// order of operations are that implementation's and must not be changed independently.
struct Qwen4ExpNGramHasher: Sendable, Equatable {
    /// The longest n-gram hashed. 3 means 2-grams and 3-grams.
    let ngramSize: Int
    let headsPerNGram: Int
    /// The token that ends a document. An n-gram never reaches back across one.
    let eosToken: Int
    /// One multiplier per position in an n-gram, newest token first.
    let multipliers: [UInt64]
    /// The number of table rows that belong to each head. Each is a prime.
    let headSizes: [Int]
    /// The first table row of each head.
    let headOffsets: [Int]
    /// The table's row count: the heads' sizes added up, rounded up to `divisor`.
    let tableRows: Int

    /// How many earlier tokens an n-gram can reach back to.
    var contextLength: Int { ngramSize - 1 }
    /// Rows looked up per token.
    var headCount: Int { contextLength * headsPerNGram }

    /// - Parameters:
    ///   - vocabularySize: The model's token vocabulary (`vocab_size`).
    ///   - vocabularySizeBase: Each head's size is a prime at or above this
    ///     (`ngram_vocab_size_base`).
    ///   - divisor: The table's row count is rounded up to a multiple of this
    ///     (`make_ngram_vocab_size_divisible_by`).
    ///   - seed: `seed` in the model's config, 1234 when it has none.
    ///   - pleLayerIndex: Which of the model's PLE layers this is, counting from 0.
    init(
        vocabularySize: Int,
        ngramSize: Int,
        headsPerNGram: Int,
        vocabularySizeBase: Int,
        divisor: Int,
        seed: Int,
        eosToken: Int,
        pleLayerIndex: Int
    ) {
        self.ngramSize = ngramSize
        self.headsPerNGram = headsPerNGram
        self.eosToken = eosToken
        let headCount = (ngramSize - 1) * headsPerNGram

        // Head sizes are consecutive primes, continuing from one PLE layer to the next.
        var sizes: [Int] = []
        var prime = vocabularySizeBase - 1
        for head in 0..<(pleLayerIndex + 1) * headCount {
            prime = Self.nextPrime(after: prime)
            if head >= pleLayerIndex * headCount { sizes.append(prime) }
        }
        var offsets: [Int] = []
        var total = 0
        for size in sizes {
            offsets.append(total)
            total += size
        }
        headSizes = sizes
        headOffsets = offsets
        tableRows = (total + divisor - 1) / divisor * divisor

        // Odd multipliers small enough that a token times a multiplier fits in 63 bits.
        let multiplierMax = UInt64(Int64.max) / UInt64(max(vocabularySize, 1))
        let halfBound = max(1, multiplierMax / 2)
        let baseSeed = UInt64(truncatingIfNeeded: seed &+ Self.layerPrime &* pleLayerIndex)
        multipliers = (0..<ngramSize).map { index in
            let value = baseSeed &+ Self.gamma &* UInt64(index + 1)
            return 2 * (Self.splitMix64(value) % halfBound) + 1
        }
    }

    /// The table rows for the last `count` tokens of `history`, `headCount` rows per token,
    /// one token after another.
    ///
    /// `history` is the tokens being embedded with the `contextLength` tokens that came
    /// before them in front; at the very start of a sequence those are `eosToken`. A token
    /// further back than the most recent `eosToken` before it counts as `eosToken`.
    func rows(history: [Int], count: Int) -> [Int] {
        var rows: [Int] = []
        rows.reserveCapacity(count * headCount)
        for position in (history.count - count)..<history.count {
            // The n-gram's tokens, newest first, stopping at a document boundary.
            var mixed = UInt64(truncatingIfNeeded: history[position]) &* multipliers[0]
            var isCutOff = false
            for back in 1..<ngramSize {
                let source = position - back
                isCutOff = isCutOff || source < 0 || history[source] == eosToken
                let token = isCutOff ? eosToken : history[source]
                mixed ^= UInt64(truncatingIfNeeded: token) &* multipliers[back]
                let firstHead = (back - 1) * headsPerNGram
                for head in firstHead..<firstHead + headsPerNGram {
                    rows.append(Int(mixed % UInt64(headSizes[head])) + headOffsets[head])
                }
            }
        }
        return rows
    }

    // MARK: - Arithmetic

    private static let gamma: UInt64 = 0x9E37_79B9_7F4A_7C15
    private static let layerPrime = 10007

    static func splitMix64(_ input: UInt64) -> UInt64 {
        var value = input &+ gamma
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    static func nextPrime(after value: Int) -> Int {
        var candidate = value + 1
        while !isPrime(candidate) { candidate += 1 }
        return candidate
    }

    static func isPrime(_ value: Int) -> Bool {
        if value < 2 { return false }
        if value % 2 == 0 { return value == 2 }
        var divisor = 3
        while divisor * divisor <= value {
            if value % divisor == 0 { return false }
            divisor += 2
        }
        return true
    }
}
