import Foundation

/// Qwen4-35B-A3B's byte-pair vocabulary. Based on Qwen's Apache-2.0
/// tokenization_qwen4.py. Read the two data files directly, without running Python
/// from a model folder. A rank is both a merge priority and the resulting token ID.
struct Qwen4Tokenizer: Sendable {
    enum Failure: Error { case invalidVocabulary, invalidControls, invalidMessage }

    private struct Configuration: Decodable {
        struct Token: Decodable { let content: String }
        let added_tokens_decoder: [Int: Token]
    }

    // Qwen4Tokenizer.pat_str. Keep the model's pattern fixed, independent of input.
    private static let pieces = try! NSRegularExpression(
        pattern:
            #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
    )
    private let ranks: [Data: Int]
    private let tokens: [Data]
    let controls: [String: Int]
    let bosToken: String? = nil
    let eosToken: String? = "<|im_end|>"
    let unknownToken: String? = nil

    init(vocabulary: String, config: Data, baseCount: Int = 248_044) throws {
        var ranks = [Data: Int]()
        var tokens = [Data](repeating: Data(), count: baseCount)
        ranks.reserveCapacity(baseCount)
        for line in vocabulary.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: " ")
            guard pair.count == 2, let rank = Int(pair[1]), tokens.indices.contains(rank),
                tokens[rank].isEmpty, let bytes = Data(base64Encoded: String(pair[0])), !bytes.isEmpty,
                ranks.updateValue(rank, forKey: bytes) == nil
            else { throw Failure.invalidVocabulary }
            tokens[rank] = bytes
        }
        guard ranks.count == baseCount,
            (UInt8.min...UInt8.max).allSatisfy({ ranks[Data([$0])] != nil })
        else { throw Failure.invalidVocabulary }

        let added = try JSONDecoder().decode(Configuration.self, from: config).added_tokens_decoder
        var controls = [String: Int]()
        for id in baseCount..<(baseCount + 276) {
            let name = added[id]?.content ?? "<|reserved_token_\(id)|>"
            guard controls.updateValue(id, forKey: name) == nil else { throw Failure.invalidControls }
            tokens.append(Data(name.utf8))
        }
        guard Self.requiredControls.allSatisfy({ controls[$0] != nil }) else { throw Failure.invalidControls }
        self.ranks = ranks
        self.tokens = tokens
        self.controls = controls
    }

    func convertTokenToId(_ token: String) -> Int? {
        controls[token] ?? ranks[Data(token.utf8)]
    }

    func convertIdToToken(_ id: Int) -> String? {
        tokens.indices.contains(id) ? String(decoding: tokens[id], as: UTF8.self) : nil
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        // A UTF-8 scalar can straddle tokens. Join the bytes before decoding.
        var bytes = Data()
        for id in tokenIds where tokens.indices.contains(id) && (!skipSpecialTokens || id < ranks.count) {
            bytes.append(tokens[id])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        if addSpecialTokens, let id = controls[text] { return [id] }
        let source = text as NSString
        var result: [Int] = []
        for match in Self.pieces.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let bytes = Data(source.substring(with: match.range).utf8)
            if let id = ranks[bytes] {
                result.append(id)
            } else {
                merge(bytes, into: &result)
            }
        }
        return result
    }

    /// Each byte has a rank. Merge the lowest ranked adjacent pair first, breaking
    /// ties left to right. Repeated runs of the same pair take a single pass.
    private func merge(_ bytes: Data, into result: inout [Int]) {
        var parts = bytes.map { Data([$0]) }
        while parts.count > 1 {
            var best = Int.max
            var merges: [Int] = []
            for index in 1..<parts.count {
                guard let rank = ranks[parts[index - 1] + parts[index]], rank <= best else { continue }
                if rank < best {
                    best = rank
                    merges.removeAll(keepingCapacity: true)
                }
                if merges.last != index - 1 { merges.append(index) }
            }
            guard !merges.isEmpty else { break }
            for index in merges {
                parts[index - 1] = tokens[best]
                parts[index] = Data()
            }
            parts.removeAll(where: \.isEmpty)
        }
        result.append(contentsOf: parts.compactMap { ranks[$0] })
    }
}
