# Attachments

A user message can carry text files, PDFs and images. A file is read once, when it is attached, and the app keeps what it read: the text of a text file or PDF, or a copy of an image. Changing or deleting the file afterwards does not change the chat. The app keeps the file's name and never its path.

Attachments work in both chat and agent sessions, saved or zero retention. Attaching a file gives an agent only that copy, not access to the file.

## Attaching

Use the paperclip, drop files on the chat, or paste. Pasting attaches files copied in the Finder, or a picture on the pasteboard with no text beside it, such as a screenshot.

Until the message is sent, each attachment is a chip above the message field with its name, its size and, for text, an estimate of its tokens (one per four bytes). Click a chip to see what was read. Send is off while a file is still being read, so a message never leaves without one. Editing a sent message keeps its attachments and can add or remove them.

A draft's attachments are held in memory only, like its text.

## Kinds

The content decides what a file is. A name matters only when it claims a PDF or an image, and then the bytes have to bear it out.

| Kind | Accepted | Kept |
|---|---|---|
| Text | UTF-8, or UTF-16 with a byte-order mark, with no zero characters | The text, unchanged |
| PDF | Any PDF with a text layer. There is no text recognition, so a scan is refused. | The text of its pages |
| Image | PNG, JPEG, HEIC, HEIF, TIFF, GIF, WebP, AVIF, BMP | A normalized copy ([Images](#images)) |

Anything else is refused, and so is a file over a limit. Nothing is cut down to fit. A line above the composer says why.

## Limits

| Limit | Value |
|---|---|
| File size | 50 MB |
| Text in one attachment | 1 MB of UTF-8 |
| Attachments in one message | 10 |
| Pixels in an image file | 100 megapixels |
| Longer side of a stored image | 2,048 pixels |

`AttachmentLimits.standard` holds these. The file is opened once and never read past the size limit, even if it grows while it is being read. An image's pixel count comes from its header, before anything is decoded.

## What the model is shown

Text attachments come first, in order, then what the user typed, separated by blank lines:

```text
<attachment name="notes.txt">
the text of the file
</attachment>

What does this say?
```

A file cannot close its own block. `</attachment` in its text is escaped, including lookalike spellings that a tokenizer could normalize into it.

`ChatMessage.promptText` is the only place that builds this text. It must return the same text for the same message every time, or follow-ups lose the prompt cache.

Attachments count against the context window. When a conversation is trimmed, a message goes with its attachments or not at all.

## Images

The app never keeps the original image file. It decodes the picture, turns it upright, scales it down to 2,048 pixels if it is larger, converts it to 8-bit sRGB and encodes it again from the pixels alone. The copy has no location, date, camera or other metadata. It is a PNG when the source was lossless or has transparency, otherwise a JPEG. An opaque PNG over 2 MB becomes a JPEG.

Only models marked **Images** in the picker are shown images. With any other model:

- Send stays off while the message has an image.
- After switching models mid-chat, earlier images are left out of the prompt and their chips say "Not shown to this model". They return if you switch back.

A model receives the pixels but not the image's file name.

## Storage

A saved chat keeps attachments in the database, in `message_attachments`, and they are deleted with their message. Sidebar search does not look inside them. A zero retention chat keeps them in memory.

## Privacy

- Reading a file writes nothing to disk, and only files on this Mac can be attached.
- macOS remembers the last folder a file panel showed in the app's preferences. The app removes that record when a panel closes and at launch, so it does not reveal where an attachment came from.

## In the code

`AppCore/Attachment.swift` (the format, limits and refusals), `AppCore/ImageNormalizer.swift`, `AppUI/AttachmentReader.swift`, `AppUI/AttachmentTray.swift`, and `surfaces/chat/attachments.tsx` in the renderer. The page is never given a file's path: the preload passes dropped files to the main process, which hands them to Swift.
