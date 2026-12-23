import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// An MP4 held in memory, as an asset AVFoundation can play. See
/// docs/spec/video-generation.md, "In the transcript".
///
/// A generated video is kept with its chat, in the database or, for an anonymous chat, in
/// memory only. To play it, AVFoundation is given an address of a scheme of the app's own
/// (`localagent-video:`) and this object answers every request for it from the bytes in
/// memory. No file is written and nothing is fetched: the address names no file and no
/// server, and AVFoundation sends whatever it reads through `resourceLoader` to this
/// delegate.
///
/// AVFoundation holds the delegate weakly: whoever plays the asset keeps this object.
public final class InMemoryVideo: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    /// The scheme of the address the asset is given.
    public static let scheme = "localagent-video"

    public let data: Data
    public let asset: AVURLAsset
    private let queue = DispatchQueue(label: "localagent.in-memory-video")

    public init(_ data: Data) {
        self.data = data
        // A new name for each, so AVFoundation never answers one video from another's cache.
        asset = AVURLAsset(url: URL(string: "\(Self.scheme):///\(UUID().uuidString).mp4")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        answer(loadingRequest)
        return true
    }

    /// Answers one request: what the resource is, and the bytes it asks for.
    func answer(_ request: AVAssetResourceLoadingRequest) {
        if let information = request.contentInformationRequest {
            information.contentType = UTType.mpeg4Movie.identifier
            information.contentLength = Int64(data.count)
            information.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            let range = Self.range(
                offset: wanted.requestedOffset,
                length: wanted.requestedLength,
                toEnd: wanted.requestsAllDataToEndOfResource,
                of: data.count
            )
            if !range.isEmpty { wanted.respond(with: data.subdata(in: range)) }
        }
        request.finishLoading()
    }

    /// The bytes a request asks for, held to the data's own bounds: from `offset`, `length`
    /// bytes or to the end.
    static func range(offset: Int64, length: Int, toEnd: Bool, of count: Int) -> Range<Int> {
        let start = Int(clamping: max(offset, 0))
        guard start < count else { return count..<count }
        let end = toEnd ? count : min(count, start + max(length, 0))
        return start..<end
    }
}
