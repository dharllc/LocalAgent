import AppCore
import Foundation

/// A message sent while the chat was busy, waiting its turn to go out: its text and the
/// files and images that were attached to it.
///
/// Like the composer's draft and its attachments, a queued message is something the user
/// has not sent yet: it is held in memory, in either privacy mode, and is never saved. An
/// attachment is the snapshot the composer made of the file (its text, or the copy of an
/// image), so nothing is read again, and nothing is written, when the message goes out.
struct QueuedMessage: Identifiable, Equatable {
    let id: UUID
    var text: String
    var attachments: [Attachment]
    /// Where the message was queued. Its response is
    /// recorded with this, wherever the conversation is by the time the message goes out.
    var origin: GenerationOrigin

    init(id: UUID = UUID(), text: String, attachments: [Attachment] = [], origin: GenerationOrigin = .window) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.origin = origin
    }

    /// What the message's row in the queue says: the text, or, for a message that is only
    /// attachments, their names.
    var summary: String {
        text.isEmpty ? attachments.map(\.fileName).joined(separator: ", ") : text
    }

    /// How many files go with the message, for the row: "1 file", "3 files". `nil` for none.
    var attachmentNote: String? {
        attachments.isEmpty ? nil : attachments.count == 1 ? "1 file" : "\(attachments.count) files"
    }
}

/// The arithmetic of dragging one row of the queue to a new place. The view tracks the
/// pointer; this says where the row would land and which rows make room for it.
struct QueueReorder: Equatable {
    /// The index of the row being dragged.
    let source: Int
    /// How far the pointer has moved since the drag began, downwards positive.
    let translation: Double
    /// The height of one row including the gap to the next. Rows are all the same height.
    let rowHeight: Double
    /// How many rows the queue has.
    let count: Int

    /// The index the dragged row would have if it were dropped now: one place for every
    /// row height it has been dragged, kept inside the queue.
    var destination: Int {
        guard count > 0, rowHeight > 0 else { return source }
        let moved = source + Int((translation / rowHeight).rounded())
        return min(max(moved, 0), count - 1)
    }

    /// How far the row at `index` is drawn from its place while the drag is on: the
    /// dragged row follows the pointer, kept inside the queue, and the rows it has passed
    /// step one place aside.
    func offset(forRow index: Int) -> Double {
        if index == source {
            return min(max(translation, -Double(source) * rowHeight), Double(count - 1 - source) * rowHeight)
        }
        if source < destination, index > source, index <= destination { return -rowHeight }
        if destination < source, index >= destination, index < source { return rowHeight }
        return 0
    }
}
