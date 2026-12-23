import AgentTools
import AppCore
import CoreGraphics
import Foundation
import Inference
import Observation

/// One tool call of a response, as a row in the transcript: the tool, what it acts on, how
/// it went, and behind the disclosure its arguments and its output.
///
/// A row belongs to the assistant message that made the call. The `.tool` message that
/// answers it is never shown on its own; its result is shown here.
@MainActor
@Observable
final class ToolCallViewModel: Identifiable {
    /// Where a call is on its way to a result.
    enum State: Hashable {
        /// The model is still writing the call: the response is streaming, and the call is
        /// shown as far as it has been written.
        case writing
        /// Listed in the response; not started yet (an earlier call is still running).
        case waiting
        case running
        /// Paused until the user answers the permission prompt.
        case awaitingPermission
        case finished(ToolOutcome)
        /// A saved chat has the call and no result: the app quit while it was running.
        case unanswered
    }

    /// One argument of the call, for the expanded row.
    struct Argument: Identifiable, Hashable {
        var name: String
        var value: String
        var id: String { name }
    }

    nonisolated let id = UUID()
    /// The call. While the model is writing it, it is the call as far as it has got, with
    /// no identifier yet; once the response is over, it is the call itself.
    private(set) var call: ToolCall
    private(set) var state: State
    private(set) var result: ToolResult?
    /// The last thing heard of an image being made. `nil` for every other tool, and until
    /// the image tool reports.
    private(set) var imageProgress: ImageGenerationProgress?
    /// The last thing heard of a video being made. `nil` for every other tool, and until
    /// the video tool reports.
    private(set) var videoProgress: VideoGenerationProgress?
    /// Whether the arguments and the output are showing. Kept here, not in the view, so a
    /// row scrolled out of a long transcript and back is still open.
    var isExpanded = false
    /// The decoded pictures of ``images``. In memory only, and let go with the row.
    @ObservationIgnored private var pictures: [UUID: CGImage] = [:]
    /// What each of ``videos`` is, read once from its MP4. In memory only.
    @ObservationIgnored private var videoFacts: [UUID: MP4Facts] = [:]
    /// Each of ``videos`` as something to play, made once. In memory only, and let go with
    /// the row: it is what keeps the player's source of bytes alive (`InMemoryVideo`).
    @ObservationIgnored private var playables: [UUID: InMemoryVideo] = [:]

    /// - Parameter isLive: Whether the call belongs to the turn in progress. A call loaded
    ///   from a saved chat without its result is shown as unanswered.
    init(_ call: ToolCall, isLive: Bool) {
        self.call = call
        state = isLive ? .waiting : .unanswered
    }

    /// A call of the response that is still streaming: being written, or written and
    /// waiting for the response to end (`ToolLoopEvent.toolCallDraft`).
    init(streaming call: ToolCall, isComplete: Bool) {
        self.call = call
        state = isComplete ? .waiting : .writing
    }

    // MARK: What the turn reports

    /// More of a call that is being written, or the call now that it is written. Only a
    /// call of the streaming response changes this way: one that has begun to run is past
    /// being written.
    func show(_ call: ToolCall, isComplete: Bool) {
        guard state == .writing || state == .waiting else { return }
        self.call = call
        state = isComplete ? .waiting : .writing
    }

    /// The response is over, and `call` is the call this row has been showing: it is now
    /// listed, waiting to be run. The row stays the same row, opened or not.
    func settle(as call: ToolCall) {
        self.call = call
        state = .waiting
    }

    func markRunning() {
        state = .running
    }

    func markAwaitingPermission() {
        state = .awaitingPermission
    }

    /// Where the image of a `generate_image` call has got to.
    func note(_ progress: ImageGenerationProgress) {
        imageProgress = progress
    }

    /// Where the video of a `generate_video` call has got to.
    func note(video progress: VideoGenerationProgress) {
        videoProgress = progress
    }

    func finish(with result: ToolResult) {
        self.result = result
        state = .finished(result.outcome)
    }

    /// The turn is over and this call never got a result. That cannot happen while the
    /// loop keeps its promise; the row says so instead of spinning for ever.
    func abandon() {
        if result == nil { state = .unanswered }
    }

    // MARK: Display

    /// Show or hide the arguments and the output.
    func toggle() {
        isExpanded.toggle()
    }

    /// The tool's name. For a tool of an MCP server this is the tool's own name, not the
    /// longer one it was offered to the model under; ``serverName`` says whose it is.
    var name: String { call.server?.toolName ?? call.name }

    /// The MCP server whose tool was called. `nil` for a built-in tool.
    var serverName: String? { call.server?.serverName }

    /// What the call acts on: the path, the search pattern or the command. For a server's
    /// tool, whose arguments the app knows nothing about, all of them as one line of JSON.
    var target: String {
        if isImageCall { return ImageTool.target(of: call) ?? "" }
        if isVideoCall { return VideoTool.target(of: call) ?? "" }
        guard call.server != nil else { return ToolKind.target(of: call) ?? SkillTool.target(of: call) ?? "" }
        return call.arguments.isEmpty ? "" : JSONValue.object(call.arguments).jsonString()
    }

    /// Whether the call is to the image tool, `generate_image`.
    var isImageCall: Bool { call.server == nil && call.name == ImageTool.name }

    /// Whether the call is to the video tool, `generate_video`.
    var isVideoCall: Bool { call.server == nil && call.name == VideoTool.name }

    /// The videos the call made, which the row shows under its header whether or not it is
    /// opened: for `generate_video`, the one video. Empty until the call has its result, and
    /// for every other tool.
    var videos: [Attachment] { result?.attachments.filter { $0.kind == .video } ?? [] }

    /// Whether the call's videos are hidden, each shown as a gray box: what the eye on the
    /// row's header says. `false` for a call with none.
    var videosHidden: Bool { !videos.isEmpty && videos.allSatisfy(\.isHidden) }

    /// What the call made for the user to look at, under its header: its picture or its
    /// video. The eye on the header is there when it has one, and hides it.
    var madeMedia: [Attachment] { images + videos }

    /// Whether what the call made is hidden: the eye on the header is struck through.
    var mediaHidden: Bool { imagesHidden || videosHidden }

    /// What the eye on the header does when clicked: "Hide Image", "Show Image", "Hide
    /// Video" or "Show Video".
    var visibilityTitle: String { (mediaHidden ? "Show " : "Hide ") + (isVideoCall ? "Video" : "Image") }

    /// The eye's tooltip: "Hide the image", "Show the video", and so on.
    var visibilityHelp: String { (mediaHidden ? "Show the " : "Hide the ") + (isVideoCall ? "video" : "image") }

    /// The size and length of one of ``videos``, read once from its MP4: what the row is
    /// laid out by before the video itself is loaded. `nil` when it cannot be read.
    func facts(for video: Attachment) -> MP4Facts? {
        if let known = videoFacts[video.id] { return known }
        guard let data = video.data, let facts = MP4Encoder.facts(of: data) else { return nil }
        videoFacts[video.id] = facts
        return facts
    }

    /// One of ``videos``, made once into something a player can play from memory. No file
    /// is written for it. `nil` when there are no bytes to play.
    func playable(for video: Attachment) -> InMemoryVideo? {
        if let known = playables[video.id] { return known }
        guard let data = video.data else { return nil }
        let playable = InMemoryVideo(data)
        playables[video.id] = playable
        return playable
    }

    /// What a generated video is called where it is described to assistive technology and
    /// to the chat window's page: the app made it, so it has no file's name.
    static let videoLabel = "Generated video"

    /// The images the call made, which the row shows under its header whether or not it is
    /// opened: for `generate_image`, the one picture. Empty until the call has its result,
    /// and for every other tool.
    var images: [Attachment] { result?.attachments.filter { $0.kind == .image } ?? [] }

    /// Whether the call's pictures are hidden, each shown as a gray box: what the eye on the
    /// row's header says. `false` for a call with none.
    var imagesHidden: Bool { !images.isEmpty && images.allSatisfy(\.isHidden) }

    /// Hides one of ``images``, or one of ``videos``, or shows it again. The chat keeps the
    /// choice (`ChatViewModel.setImage(_:hidden:)`, `setVideo(_:hidden:)`); this is what the
    /// row shows.
    func setImage(_ id: UUID, hidden: Bool) {
        guard let index = result?.attachments.firstIndex(where: { $0.id == id }) else { return }
        result?.attachments[index].isHidden = hidden
    }

    /// An image of ``images`` decoded for showing, once: a row is drawn again whenever the
    /// transcript is. `nil` when its bytes cannot be decoded.
    func picture(for image: Attachment) -> CGImage? {
        if let known = pictures[image.id] { return known }
        guard let data = image.data, let decoded = ImageNormalizer.image(from: data, maxSide: Self.pictureSide)
        else { return nil }
        pictures[image.id] = decoded
        return decoded
    }

    /// What a generated image is called where it is described to assistive technology and
    /// when it is saved: the app made it, so it has no file's name.
    static let pictureLabel = "Generated image"

    /// The longer side an image is decoded at for showing: every shape the image tool
    /// makes is within it, so the picture is shown as it was made.
    static let pictureSide = 2_048

    var isInProgress: Bool { state == .running || state == .waiting || state == .writing }

    var symbolName: String {
        if call.server != nil { return "puzzlepiece.extension" }
        if isImageCall { return "photo" }
        if isVideoCall { return "film" }
        switch SkillTool(rawValue: call.name) {
        case .useSkill: return "book.closed"
        case .saveSkill: return "square.and.arrow.down"
        case .removeSkill: return "trash"
        case nil: break
        }
        return switch ToolKind(rawValue: call.name) {
        case .listFiles: "folder"
        case .readFile: "doc.text"
        case .search: "magnifyingglass"
        case .writeFile: "square.and.pencil"
        case .editFile: "pencil.line"
        case .runCommand: "terminal"
        case nil: "questionmark.square.dashed"
        }
    }

    /// What the call does, in a word or two, for its line in the transcript: "Read" before
    /// the file's path, "Run" before the command. A server's tool has the name its server
    /// gave it, and a tool there is none of the name the model wrote.
    var title: String {
        if call.server != nil { return name }
        if isImageCall { return "Make image" }
        if isVideoCall { return "Make video" }
        switch SkillTool(rawValue: call.name) {
        case .useSkill: return "Use skill"
        case .saveSkill: return "Save skill"
        case .removeSkill: return "Remove skill"
        case nil: break
        }
        return switch ToolKind(rawValue: call.name) {
        case .listFiles: "List"
        case .readFile: "Read"
        case .search: "Search"
        case .writeFile: "Write"
        case .editFile: "Edit"
        case .runCommand: "Run"
        case nil: name
        }
    }

    var statusLabel: String {
        switch state {
        case .writing: isImageCall || isVideoCall ? "Writing the prompt" : "Writing"
        case .waiting: "Waiting"
        case .running: isImageCall ? imageProgressLabel : isVideoCall ? videoProgressLabel : "Running"
        case .awaitingPermission: "Needs permission"
        case .finished(.succeeded): "Done"
        case .finished(.failed): "Error"
        case .finished(.denied): "Denied"
        case .finished(.stopped): "Stopped"
        case .unanswered: "No result"
        }
    }

    /// What the row says while `generate_image` runs: which of its stages the image is at.
    private var imageProgressLabel: String {
        switch imageProgress {
        case nil: "Making the image"
        case .loading: "Loading the image model"
        case .encodingPrompt: "Reading the prompt"
        case .encodingImages: "Reading the picture"
        case .denoising(let step, let total): "Making the image, step \(step) of \(total)"
        case .decoding: "Finishing the image"
        }
    }

    /// What the row says while `generate_video` runs: which of its stages the video is at.
    private var videoProgressLabel: String {
        switch videoProgress {
        case nil: "Making the video"
        case .loading: "Loading the video model"
        case .encodingPrompt: "Reading the prompt"
        case .denoising(let step, let total): "Making the video, step \(step) of \(total)"
        case .decoding: "Finishing the video"
        }
    }

    /// What the row says of how the call is doing: its status and, once it has finished,
    /// how long the tool ran, for example `Done · 0.4 s`.
    func statusText(locale: Locale = .autoupdatingCurrent) -> String {
        [statusLabel, durationText(locale: locale)].compactMap { $0 }.joined(separator: StatsFormatter.separator)
    }

    /// How long the tool ran, once the call has its result: `0.4 s`, `12 s`, `1 min 5 s`.
    /// `nil` until then, when nothing ran (the call was denied, malformed or never
    /// started), and for a call saved before calls were timed. The time the user took to
    /// answer a permission prompt is not in it.
    func durationText(locale: Locale = .autoupdatingCurrent) -> String? {
        result?.durationMs.map { StatsFormatter(locale: locale).span(milliseconds: $0) }
    }

    /// The skill a `use_skill` call read, once the call has succeeded. `nil` for every other
    /// call, and for one that asked for a skill there is none of.
    var skillUsed: String? {
        guard call.server == nil, SkillTool(rawValue: call.name) == .useSkill, state == .finished(.succeeded) else {
            return nil
        }
        return call.arguments["name"]?.stringValue
    }

    /// The call's arguments, the ones that say what it acts on first.
    var arguments: [Argument] {
        call.arguments.sorted { Self.rank($0.key) < Self.rank($1.key) }.map { name, value in
            Argument(name: name, value: Self.text(of: value))
        }
    }

    /// What the tool returned, or the explanation of what went wrong.
    var output: String? { result?.content }

    /// Nine at most: the rank is compared as text, with one digit for the position.
    private static let leadingArguments = [
        "path", "command", "glob", "regex", "old_text", "new_text", "content", "name", "folder",
    ]

    private static func rank(_ name: String) -> String {
        let position = leadingArguments.firstIndex(of: name) ?? leadingArguments.count
        return "\(position) \(name)"
    }

    /// A string is shown as it is, so a file's content reads as the file; anything else as JSON.
    private static func text(of value: JSONValue) -> String {
        value.stringValue ?? value.jsonString()
    }
}
