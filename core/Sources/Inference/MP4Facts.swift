import Foundation

/// What a video the app wrote is, read from its MP4's boxes: its size, its frames and how
/// long it plays. See docs/spec/video-generation.md, "What is kept".
///
/// A generated video is kept as its MP4 alone, so its row in the transcript learns its size
/// and length from the file, at once and without decoding it: from the track header
/// (`moov/trak/tkhd`), the media header (`moov/trak/mdia/mdhd`), the handler that says the
/// track is video (`moov/trak/mdia/hdlr`) and the runs of samples of the file's fragments
/// (`moof/traf/trun`, with the defaults of `tfhd` and of `moov/mvex/trex`). That is the
/// layout `MP4Encoder` writes: a fragmented MPEG-4 file with one video track, and a sound
/// track beside it when the video has sound. A plain MP4, with its samples listed in `moov`,
/// is not read: the app never writes one.
public struct MP4Facts: Hashable, Sendable {
    public var width: Int
    public var height: Int
    /// The samples of the video track, which for a video the app wrote are its frames.
    public var frameCount: Int
    /// How long the video plays: the durations of its samples, in seconds.
    public var seconds: Double
    /// Whether the file has a sound track.
    public var hasSound: Bool

    public init(width: Int, height: Int, frameCount: Int, seconds: Double, hasSound: Bool = false) {
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.seconds = seconds
        self.hasSound = hasSound
    }

    /// The facts of the MP4 in `data`, or `nil` when it is not a fragmented MP4 with a video
    /// track of a positive size, a time scale and at least one sample.
    public static func read(_ data: Data) -> MP4Facts? {
        let bytes = [UInt8](data)
        var reader = Reader()
        reader.walk(bytes, from: 0, to: bytes.count, path: [])
        guard let video = reader.video, video.width > 0, video.height > 0, video.timescale > 0,
            reader.frameCount > 0
        else { return nil }
        return MP4Facts(
            width: video.width,
            height: video.height,
            frameCount: reader.frameCount,
            seconds: Double(reader.duration) / Double(video.timescale),
            hasSound: reader.hasSound
        )
    }

    /// Walks the boxes, keeping what the facts are made of.
    private struct Reader {
        /// What one `trak` says of itself.
        struct Track {
            var id: UInt64?
            var width = 0
            var height = 0
            var timescale: UInt64 = 0
            var handler = ""
        }

        /// The track being read, between its `trak` box's start and end.
        var track = Track()
        /// The first video track.
        var video: Track?
        var hasSound = false
        var frameCount = 0
        var duration: UInt64 = 0
        /// `trex`'s default sample duration of each track, for runs that give none of their own.
        var movieDefaultDurations: [UInt64: UInt64] = [:]
        /// The track of the fragment being read, as its `tfhd` names it.
        var fragmentTrack: UInt64?
        /// `tfhd`'s default sample duration, for the runs of the fragment being read.
        var fragmentDefaultDuration: UInt64?

        /// The boxes whose children are read.
        static let containers: Set<String> = ["moov", "trak", "mdia", "mvex", "moof", "traf"]

        mutating func walk(_ bytes: [UInt8], from start: Int, to end: Int, path: [String]) {
            var offset = start
            while offset + 8 <= end {
                var size = Int(Self.number(bytes, at: offset, count: 4))
                var header = 8
                if size == 1 {
                    guard offset + 16 <= end else { return }
                    size = Int(clamping: Self.number(bytes, at: offset + 8, count: 8))
                    header = 16
                } else if size == 0 {
                    size = end - offset
                }
                guard size >= header, offset + size <= end else { return }
                let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
                let body = (offset + header)..<(offset + size)
                if Self.containers.contains(type) {
                    if type == "traf" {
                        fragmentDefaultDuration = nil
                        fragmentTrack = nil
                    }
                    if type == "trak" { track = Track() }
                    walk(bytes, from: body.lowerBound, to: body.upperBound, path: path + [type])
                    if type == "trak" { finish(track) }
                } else {
                    read(type, Array(bytes[body]), in: path)
                }
                offset += size
            }
        }

        private mutating func read(_ type: String, _ box: [UInt8], in path: [String]) {
            var cursor = Cursor(box)
            switch (type, path.last) {
            case ("tkhd", "trak"):
                // Version 0 has four-byte times and duration, version 1 eight-byte; the
                // track's number follows the two times, and the size is in 16.16 fixed point
                // after the layer, the volume and the matrix.
                guard let version = cursor.byte() else { return }
                cursor.skip(version == 1 ? 3 + 8 + 8 : 3 + 4 + 4)
                track.id = cursor.number(4)
                cursor.skip((version == 1 ? 4 + 8 : 4 + 4) + 8 + 2 + 2 + 2 + 2 + 36)
                guard let fixedWidth = cursor.number(4), let fixedHeight = cursor.number(4) else { return }
                track.width = Int(fixedWidth >> 16)
                track.height = Int(fixedHeight >> 16)
            case ("mdhd", "mdia"):
                guard let version = cursor.byte() else { return }
                cursor.skip(version == 1 ? 3 + 8 + 8 : 3 + 4 + 4)
                track.timescale = cursor.number(4) ?? 0
            case ("hdlr", "mdia"):
                // Version and flags, a reserved word, then the handler: `vide` or `soun`.
                cursor.skip(4 + 4)
                track.handler = cursor.number(4).map(Self.fourCharacters) ?? ""
            case ("trex", "mvex"):
                cursor.skip(4)
                guard let id = cursor.number(4) else { return }
                cursor.skip(4)
                movieDefaultDurations[id] = cursor.number(4) ?? 0
            case ("tfhd", "traf"):
                guard let flags = cursor.flags() else { return }
                fragmentTrack = cursor.number(4)
                if flags & 0x01 != 0 { cursor.skip(8) }
                if flags & 0x02 != 0 { cursor.skip(4) }
                if flags & 0x08 != 0 { fragmentDefaultDuration = cursor.number(4) }
            case ("trun", "traf"):
                readRun(&cursor)
            default:
                break
            }
        }

        /// A track has been read whole: the first video track is the one the facts are of.
        private mutating func finish(_ track: Track) {
            if track.handler == "soun" { hasSound = true }
            if track.handler == "vide", video == nil { video = track }
        }

        /// A run of samples of the video track: how many, and how long each plays (its own
        /// duration when the run lists one for each sample, else the fragment's default, else
        /// the movie's). A run that says it has more samples than its box holds counts those
        /// it holds. The runs of other tracks are skipped.
        private mutating func readRun(_ cursor: inout Cursor) {
            guard let videoID = video?.id, fragmentTrack == videoID else { return }
            guard let flags = cursor.flags(), let count = cursor.number(4) else { return }
            if flags & 0x001 != 0 { cursor.skip(4) }
            if flags & 0x004 != 0 { cursor.skip(4) }
            guard !cursor.isPastEnd else { return }
            let fallback = fragmentDefaultDuration ?? movieDefaultDurations[videoID] ?? 0
            let fields = [0x100, 0x200, 0x400, 0x800].filter { flags & UInt64($0) != 0 }.count
            guard fields > 0 else {
                frameCount += Int(clamping: count)
                duration += count &* fallback
                return
            }
            let held = min(Int(clamping: count), cursor.remaining / (4 * fields))
            let ownDurations = flags & 0x100 != 0
            for _ in 0..<held {
                // The run holds every sample's fields, so each is there to read.
                let own = ownDurations ? cursor.number(4) : nil
                cursor.skip(4 * (ownDurations ? fields - 1 : fields))
                duration += own ?? fallback
            }
            frameCount += held
        }

        static func number(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
            bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | UInt64($1) }
        }

        /// A four-character code, as a box or a handler is named.
        static func fourCharacters(_ code: UInt64) -> String {
            String(decoding: (0..<4).map { UInt8(truncatingIfNeeded: code >> (8 * (3 - $0))) }, as: UTF8.self)
        }
    }

    /// Reads big-endian numbers from the body of one box, never past its end.
    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0
        /// Whether a read or a skip has gone past the end of the box.
        private(set) var isPastEnd = false

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func byte() -> UInt8? {
            number(1).map(UInt8.init)
        }

        /// The version byte, then the three bytes of flags, as a full box begins.
        mutating func flags() -> UInt64? {
            guard byte() != nil else { return nil }
            return number(3)
        }

        mutating func number(_ count: Int) -> UInt64? {
            guard offset + count <= bytes.count else {
                isPastEnd = true
                return nil
            }
            defer { offset += count }
            return Reader.number(bytes, at: offset, count: count)
        }

        mutating func skip(_ count: Int) {
            offset += count
            if offset > bytes.count { isPastEnd = true }
        }

        /// The bytes left after the cursor.
        var remaining: Int { max(bytes.count - offset, 0) }
    }
}

extension MP4Encoder {
    /// The size, frames and length of an MP4 this encoder wrote (``MP4Facts``), read from
    /// its boxes without decoding it. `nil` for anything else.
    public static func facts(of data: Data) -> MP4Facts? {
        MP4Facts.read(data)
    }
}
