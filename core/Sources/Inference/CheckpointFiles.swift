import Foundation

/// A model's weight files, and how much of them loading reads. Shared by the architectures
/// the app implements itself, each of which leaves part of its checkpoint unread.
enum CheckpointFiles {
    /// The model's weight files: those `model.safetensors.index.json` names, or else every
    /// `model*.safetensors` in the folder.
    static func weightFiles(in directory: URL) -> [URL] {
        struct Index: Decodable {
            var weightMap: [String: String]

            private enum CodingKeys: String, CodingKey {
                case weightMap = "weight_map"
            }
        }
        let names: [String]
        if let data = try? Data(contentsOf: directory.appending(path: "model.safetensors.index.json")),
            let index = try? JSONDecoder().decode(Index.self, from: data)
        {
            names = Set(index.weightMap.values).sorted()
        } else {
            names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                .filter { $0.hasPrefix("model") && $0.hasSuffix(".safetensors") }
                .sorted()
        }
        return names.map { directory.appending(path: $0) }
    }

    /// The bytes of the tensors `isLoaded` accepts, in all of the folder's weight files, or
    /// `nil` when there are none or one cannot be read. Only the files' tables of contents
    /// are read.
    static func bytes(in directory: URL, where isLoaded: (String) -> Bool) -> Int64? {
        let files = weightFiles(in: directory)
        var total: Int64 = 0
        for file in files {
            guard let header = try? SafetensorsHeader(contentsOf: file) else { return nil }
            for (key, tensor) in header.tensors where isLoaded(key) {
                total += Int64(tensor.byteRange.count)
            }
        }
        return files.isEmpty ? nil : total
    }
}
