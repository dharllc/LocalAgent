import AppCore
import Foundation
import Inference
import Persistence
import Testing
import UniformTypeIdentifiers

@testable import AppUI

/// Image input through the whole app (docs/spec/attachments.md, "Images"): real image
/// files read and copied by the real reader, a model folder the real catalog and the real
/// image-support check find to be a vision model, the real view model and inference
/// service, a scripted engine in place of MLX, and the real database or in-memory store.
///
/// The images to attach live in a folder of their own, outside the sandbox whose every file
/// is searched. A photograph among them carries metadata with markers in it: none of that
/// may reach any file.
@MainActor
@Suite("Images, end to end", .hangBackstop)
struct ImageEndToEndTests {
    private func attach(_ urls: [URL], to chat: ChatViewModel) async {
        chat.attach(urls)
        await chat.attachments.settle()
        await chat.editAttachments.settle()
    }

    private func send(_ text: String, in chat: ChatViewModel, reply: ScriptedEngine.Response, on harness: LiveHarness)
        async
    {
        await harness.engine.enqueue(reply)
        chat.draft = text
        chat.send()
        await chat.generationTask?.value
    }

    /// A sandbox with the vision fixture model beside the plain one, and its harness.
    private func launch(_ sandbox: LiveSandbox) async throws -> LiveHarness {
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()
        return harness
    }

    /// A photograph with metadata, and a screenshot-like picture that does not compress.
    private func pictures(in files: ScratchFiles, tag: String) throws -> (photo: URL, shot: URL) {
        let photo = try files.write("\(tag)-PHOTO.jpg", data: TestImage.photographWithMetadata(width: 640, height: 480))
        let shot = try files.writeImage("\(tag)-SHOT.png", width: 200, height: 150, fill: .noise(seed: 21))
        return (photo, shot)
    }

    /// Runs of bytes from the stored copies of images, for searching files.
    private func signatures(_ attachments: [Attachment]) -> [Data] {
        attachments.compactMap(\.data).map { TestImage.signature(of: $0) }
    }

    private func assertNoPath(of files: ScratchFiles, in sandbox: LiveSandbox) throws {
        for needle in [files.path, files.folder.lastPathComponent, "SOURCE-FOLDER"] {
            #expect(try sandbox.filesContaining(needle).isEmpty, "\(needle)")
            #expect(try !sandbox.preferencesDump().contains(needle), "\(needle)")
        }
    }

    /// No file in the sandbox, and nothing in preferences, holds any of the metadata that
    /// the photograph carried.
    private func assertNoMetadata(in sandbox: LiveSandbox) throws {
        for marker in TestImage.metadataMarkers + ["MARKER", "2026:01:02"] {
            #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)")
            #expect(try !sandbox.preferencesDump().contains(marker), "\(marker)")
        }
    }

    // MARK: The catalog and the picker

    @Test("The catalog finds the vision model by its files, and the picker marks it")
    func detection() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addVisionModel()
        // A vision configuration of a type the engine library does not have.
        try sandbox.addModel("mlx-community/Fixture-Future-VLM", modelType: "future_vlm", vision: true)
        let harness = try await launch(sandbox)

        let models = await harness.environment.catalog.models()

        let support = Dictionary(uniqueKeysWithValues: models.map { ($0.ref.repoID, $0.supportsImages) })
        #expect(support[LiveSandbox.visionModel] == true)
        #expect(support[LiveSandbox.chatModel] == false)
        #expect(support["mlx-community/Fixture-Future-VLM"] == false)
        #expect(models.allSatisfy { $0.availability.isAvailable })

        let window = await harness.openWindow()
        let notes = Dictionary(
            uniqueKeysWithValues: window.chat.picker.availableEntries.map { ($0.name, $0.imageNote) }
        )
        #expect(notes[LiveSandbox.visionModel] == "Images")
        #expect(notes[LiveSandbox.chatModel] == .some(nil))
        await harness.endWindowTasks()
    }

    @Test("Wiring that is not told which models take images marks none")
    func wiringWithoutTheCheck() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addVisionModel()
        let environment = AppEnvironment.live(
            database: try await AppDatabase.open(at: sandbox.databaseURL),
            engine: ScriptedEngine(),
            isArchitectureSupported: { _ in true },
            modelFolders: [sandbox.modelFolder],
            defaults: InMemoryDefaults(suite: sandbox.suiteName),
            appVersion: LiveHarness.appVersion
        )

        let models = await environment.catalog.models()

        #expect(models.count == 2)
        #expect(models.allSatisfy { !$0.supportsImages })
    }

    // MARK: Persisted

    @Test("A persisted chat's images are shown to the model, stored without metadata, and there after a relaunch")
    func persistedRoundTrip() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addVisionModel()
        let files = try ScratchFiles(marker: "H7V4-SOURCE-FOLDER")
        let (photo, shot) = try pictures(in: files, tag: "H7V4")
        let original = try Data(contentsOf: photo)
        // The photograph really carries its metadata, and the search below can find it.
        for marker in TestImage.metadataMarkers {
            #expect(original.range(of: Data(marker.utf8)) != nil, "\(marker)")
        }
        let chatID = UUID()
        var saved: [Attachment] = []

        do {
            let harness = try await launch(sandbox)
            let window = await harness.openWindow(chatID: chatID)
            let chat = window.chat
            let vision = try await harness.selectChatModel(in: chat, LiveSandbox.visionModel)
            #expect(vision.supportsImages)
            await attach([photo, shot], to: chat)
            #expect(chat.attachments.items.map(\.fileName) == ["H7V4-PHOTO.jpg", "H7V4-SHOT.png"])
            #expect(chat.composerNotice == nil)
            // Attaching alone saves nothing.
            #expect(try sandbox.count("message_attachments") == 0)
            #expect(try sandbox.filesContaining("H7V4").isEmpty)
            #expect(try sandbox.filesContaining(anyOf: signatures(chat.attachments.items)).isEmpty)

            await send("H7V4-QUESTION what are these?", in: chat, reply: .reply("A photo and a chart."), on: harness)

            saved = try #require(chat.messages.first?.attachments)
            #expect(saved.map(\.kind) == [.image, .image])
            #expect(saved.map(\.mediaType) == ["image/jpeg", "image/png"])
            // The engine was handed both images with the message, in order, and the text alone as text.
            let request = try #require(await harness.engine.requests.first)
            #expect(ScriptedEngine.promptImages(for: request) == [saved.map(\.id)])
            #expect(ScriptedEngine.promptText(for: request) == "[user]\nH7V4-QUESTION what are these?\n")
            #expect(request.messages.last?.promptImages.map(\.data) == saved.map(\.data))

            // In the database: one row per image, with the stored copy and no text.
            let rows = try sandbox.rows(
                "SELECT seq, kind, file_name, text, media_type, length(data), byte_count FROM message_attachments ORDER BY seq"
            )
            #expect(
                rows == [
                    [
                        "0", "image", "H7V4-PHOTO.jpg", "", "image/jpeg", "\(saved[0].byteCount)",
                        "\(saved[0].byteCount)",
                    ],
                    ["1", "image", "H7V4-SHOT.png", "", "image/png", "\(saved[1].byteCount)", "\(saved[1].byteCount)"],
                ]
            )
            #expect(try sandbox.filesContaining(anyOf: signatures(saved)) == ["Database/localagent.sqlite"])
            for stored in ["H7V4-PHOTO.jpg", "H7V4-SHOT.png", "H7V4-QUESTION"] {
                #expect(try sandbox.filesContaining(stored) == ["Database/localagent.sqlite"], "\(stored)")
            }
            #expect(try sandbox.databaseFiles() == ["localagent.sqlite"], "No image file beside the database")
            // What is stored is the copy: not the file's own bytes, and none of its metadata.
            #expect(saved[0].data != original)
            #expect(try sandbox.filesContaining(anyOf: [TestImage.signature(of: original)]).isEmpty)
            try assertNoMetadata(in: sandbox)
            try assertNoPath(of: files, in: sandbox)

            // A follow-up in words hands the image turn back unchanged.
            await send("And which is newer?", in: chat, reply: .reply("The chart."), on: harness)
            let followUp = try #require(await harness.engine.requests.last)
            #expect(ScriptedEngine.promptImages(for: followUp) == [saved.map(\.id), [], []])
            await harness.endWindowTasks()
        }

        // The files are deleted. The chat has its copies and does not need them.
        try FileManager.default.removeItem(at: photo)
        try FileManager.default.removeItem(at: shot)

        // Relaunch over what the first launch left on disk.
        let harness = try await launch(sandbox)
        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat
        #expect(chat.messages.map(\.content).first == "H7V4-QUESTION what are these?")
        #expect(chat.messages.first?.attachments == saved, "The same images, byte for byte")
        #expect(chat.selectedModel?.ref.repoID == LiveSandbox.visionModel)
        #expect(saved.allSatisfy(chat.isShownToModel))
        // Each stored image can be shown: its chip's picture decodes.
        #expect(saved.compactMap(chat.thumbnails.thumbnail).count == 2)
        #expect(TestImage.size(of: try #require(saved[0].data)) == [640, 480])

        // The next turn hands the new engine the images from storage.
        await send("Anything else?", in: chat, reply: .reply("No."), on: harness)
        let request = try #require(await harness.engine.requests.last)
        #expect(ScriptedEngine.promptImages(for: request).first == saved.map(\.id))
        #expect(request.imageCount == 2)

        // A switch to the model that does not take images: the conversation carries on in
        // words, the earlier images are left out, and the transcript says so.
        try await harness.selectChatModel(in: chat)
        #expect(saved.allSatisfy { !chat.isShownToModel($0) })
        #expect(chat.chip(for: saved[0]).detail.hasSuffix(AttachmentChip.notShownNote))
        await send("In one word?", in: chat, reply: .reply("Fine."), on: harness)
        let textOnly = try #require(await harness.engine.requests.last)
        #expect(textOnly.imageCount == 0)
        #expect(ScriptedEngine.promptImages(for: textOnly).allSatisfy { $0.isEmpty })
        #expect(
            ScriptedEngine.promptText(for: textOnly).hasPrefix("[user]\nH7V4-QUESTION what are these?\n[assistant]\n")
        )
        #expect(chat.messages.last?.content == "Fine.")
        // Nothing about the images was lost by that.
        #expect(try sandbox.count("message_attachments") == 2)
        // The metrics rows count the images each prompt showed the model: two in each of
        // the three turns of the model that takes images, the earlier turn's included, and
        // none for the model that was not sent them. A number is all a row has of them.
        #expect(
            try sandbox.metricsCounts() == [
                ["0", "0", "0", "0", "2", "window"],
                ["0", "0", "0", "0", "2", "window"],
                ["0", "0", "0", "0", "2", "window"],
                ["0", "0", "0", "0", "0", "window"],
            ]
        )
        #expect(try sandbox.metricsProblems() == [])
        #expect(chat.messages.compactMap(\.metrics?.images) == [2, 2, 2, 0])
        try assertNoMetadata(in: sandbox)
        try assertNoPath(of: files, in: sandbox)
        await harness.endWindowTasks()
    }

    @Test("Removing an image in an edit, regenerating, and deleting the chat leave no removed image in any file")
    func editedAwayAndDeleted() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addVisionModel()
        let files = try ScratchFiles(marker: "H7V4-SOURCE-FOLDER")
        let (photo, shot) = try pictures(in: files, tag: "H7V4")
        let harness = try await launch(sandbox)
        let chatID = UUID()
        let window = await harness.openWindow(chatID: chatID)
        let chat = window.chat
        try await harness.selectChatModel(in: chat, LiveSandbox.visionModel)
        await attach([photo, shot], to: chat)
        await send("H7V4-QUESTION what are these?", in: chat, reply: .reply("H7V4-ANSWER a photo"), on: harness)
        let saved = try #require(chat.messages.first?.attachments)
        let (photoBytes, shotBytes) = (signatures([saved[0]]), signatures([saved[1]]))
        #expect(try sandbox.filesContaining(anyOf: photoBytes) == ["Database/localagent.sqlite"])
        #expect(try sandbox.filesContaining(anyOf: shotBytes) == ["Database/localagent.sqlite"])

        // Regenerate keeps the message and both images.
        await harness.engine.enqueue(.reply("H7V4-AGAIN a photo and a chart"))
        chat.regenerate()
        await chat.generationTask?.value
        #expect(chat.messages.first?.attachments == saved)
        #expect(try sandbox.count("message_attachments") == 2)
        #expect(try sandbox.filesContaining("H7V4-ANSWER").isEmpty)
        #expect(ScriptedEngine.promptImages(for: try #require(await harness.engine.requests.last)) == [saved.map(\.id)])

        // Edit-and-resend with the screenshot taken off: its bytes are gone from the file
        // at once, with no compaction, and the photograph that was kept is still there.
        chat.beginEdit()
        chat.editAttachments.remove(saved[1].id)
        chat.editDraft = "H7V4-EDITED what is this?"
        await harness.engine.enqueue(.reply("H7V4-SECOND a photo"))
        chat.commitEdit()
        await chat.generationTask?.value

        #expect(chat.messages.first?.attachments == [saved[0]])
        #expect(ScriptedEngine.promptImages(for: try #require(await harness.engine.requests.last)) == [[saved[0].id]])
        #expect(try sandbox.filesContaining(anyOf: shotBytes).isEmpty)
        #expect(try sandbox.filesContaining("H7V4-SHOT.png").isEmpty)
        #expect(try sandbox.filesContaining(anyOf: photoBytes) == ["Database/localagent.sqlite"])
        #expect(try sandbox.count("message_attachments") == 1)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])

        // Deleting the chat removes what is left, from every file.
        try await harness.environment.library.deleteChat(chatID)
        #expect(try sandbox.count("message_attachments") == 0)
        #expect(try sandbox.filesContaining(anyOf: photoBytes + shotBytes).isEmpty)
        #expect(try sandbox.filesContaining("H7V4").isEmpty)
        #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
        try assertNoMetadata(in: sandbox)
        try assertNoPath(of: files, in: sandbox)
        await harness.endWindowTasks()
    }

    // MARK: Anonymous

    @Test(
        "An anonymous exchange with images leaves none of them on disk: no bytes, no name, no path, no temporary file"
    )
    func anonymous() async throws {
        let sandbox = try LiveSandbox()
        try sandbox.addVisionModel()
        let harness = try await launch(sandbox)

        // A persisted chat with an image first, in the same database, so the baseline is
        // not empty and the byte search is shown to find an image that is stored.
        let controls = try ScratchFiles(marker: "W3N8-CONTROL-FOLDER")
        let persisted = await harness.openWindow()
        try await harness.selectChatModel(in: persisted.chat, LiveSandbox.visionModel)
        let control = try controls.writeImage("W3N8-CONTROL.png", width: 160, height: 120, fill: .noise(seed: 31))
        await attach([control], to: persisted.chat)
        await send("W3N8-CONTROL-QUESTION", in: persisted.chat, reply: .reply("W3N8-CONTROL-ANSWER"), on: harness)
        let controlImages = try #require(persisted.chat.messages.first?.attachments)
        #expect(try sandbox.filesContaining(anyOf: signatures(controlImages)) == ["Database/localagent.sqlite"])
        let tables = ["chats", "messages", "message_attachments", "generations"]
        let before = try tables.map(sandbox.count)
        #expect(before == [1, 2, 1, 1])
        let filesBefore = try sandbox.files()
        let temporaryBefore = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))

        // The anonymous exchange: a photograph with metadata and a pasted screenshot, a
        // question, a reply; an edit; then an image left pending and an edit left open.
        let files = try ScratchFiles(marker: "H7V4-SOURCE-FOLDER")
        let (photo, shot) = try pictures(in: files, tag: "H7V4")
        let sourceListing = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()
        let window = await harness.openAnonymousWindow()
        let chat = window.chat
        #expect(chat.isAnonymous)
        try await harness.selectChatModel(in: chat, LiveSandbox.visionModel)
        await attach([photo], to: chat)
        harness.pasteboard.clearContents()
        harness.pasteboard.setData(try Data(contentsOf: shot), forType: .png)
        #expect(chat.pasteFiles())
        await chat.attachments.settle()
        #expect(chat.attachments.items.map(\.fileName) == ["H7V4-PHOTO.jpg", "Pasted image.png"])
        var seen = chat.attachments.items

        await send("H7V4-QUESTION what are these?", in: chat, reply: .reply("H7V4-ANSWER a photo"), on: harness)
        let request = try #require(await harness.engine.requests.last)
        #expect(ScriptedEngine.promptImages(for: request) == [seen.map(\.id)])
        _ = seen.compactMap(chat.thumbnails.thumbnail)

        chat.beginEdit()
        chat.editAttachments.remove(seen[1].id)
        chat.editDraft = "H7V4-EDITED and now?"
        await harness.engine.enqueue(.reply("H7V4-SECOND a photo"))
        chat.commitEdit()
        await chat.generationTask?.value
        await attach([shot], to: chat)
        chat.beginEdit()
        await attach([shot], to: chat)
        seen += chat.attachments.items + chat.editAttachments.items

        // The conversation exists, in memory: in the one store the live factory handed out.
        let store = try #require(harness.anonymousStores.all.first as? InMemoryChatStore)
        #expect(await store.messages().first?.attachments.map(\.kind) == [.image])
        #expect(await store.messages().first?.attachments.first?.data == seen[0].data)

        // On disk: what was there before, and one metrics row per anonymous response.
        func assertNothingOnDisk() throws {
            #expect(try tables.prefix(3).map(sandbox.count) == Array(before.prefix(3)))
            #expect(
                try sandbox.rows("SELECT anonymous, COUNT(*) FROM generations GROUP BY anonymous ORDER BY anonymous")
                    == [["0", "1"], ["1", "2"]]
            )
            // Not a byte run of any image the chat held, not a name, nothing of the exchange.
            #expect(try sandbox.filesContaining(anyOf: signatures(seen)).isEmpty)
            for marker in ["H7V4", "PHOTO.jpg", "SHOT.png", "Pasted image"] {
                #expect(try sandbox.filesContaining(marker).isEmpty, "\(marker)")
                #expect(try !sandbox.preferencesDump().contains(marker), "\(marker)")
            }
            #expect(try sandbox.databaseFiles() == ["localagent.sqlite"])
            try assertNoMetadata(in: sandbox)
            try assertNoPath(of: files, in: sandbox)
            // What the anonymous rows hold of the images is how many each prompt had: two,
            // and one after the edit took one off. The rows are the documented columns'
            // values and nothing else.
            #expect(
                try sandbox.metricsCounts() == [
                    ["0", "0", "0", "0", "1", "window"],
                    ["1", "0", "0", "0", "2", "window"],
                    ["1", "0", "0", "0", "1", "window"],
                ]
            )
            #expect(try sandbox.metricsProblems() == [])
        }
        #expect(seen.count == 5, "Two sent, one pending, and the two of the edit left open")
        try assertNothingOnDisk()
        // Reading and copying the images created no file: not in the sandbox, not beside
        // the images, and nothing of theirs in the temporary folder.
        #expect(try sandbox.files() == filesBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == sourceListing)
        let added = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))
            .subtracting(temporaryBefore)
        #expect(
            !added.contains { $0.contains("H7V4-PHOTO") || $0.contains("H7V4-SHOT") || $0.contains("Pasted image") }
        )
        // The sidebar's search knows nothing of it.
        #expect(try await harness.environment.library.summaries(matching: "H7V4").isEmpty)

        // Closing the window drops the images with the conversation.
        window.close()
        await chat.closeTask?.value
        #expect(chat.messages.isEmpty)
        #expect(chat.attachments.isEmpty)
        #expect(chat.editAttachments.isEmpty)
        #expect(chat.thumbnails.count == 0)
        #expect(await store.messages().isEmpty)
        try assertNothingOnDisk()

        // The persisted chat is untouched, image included.
        #expect(persisted.chat.messages.first?.attachments == controlImages)
        #expect(try sandbox.filesContaining(anyOf: signatures(controlImages)) == ["Database/localagent.sqlite"])
        await harness.endWindowTasks()
    }
}
