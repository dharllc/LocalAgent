import AppCore
import Foundation
import ScreenshotOrganizer
import Testing

@testable import AppUI

@MainActor
@Suite("Tasks window: the screenshot organizer", .hangBackstop)
struct TasksViewModelTests {
    private let vision = ModelDescriptor.vision
    private var sight: ModelDescriptor {
        ModelDescriptor.fixture("mlx-community/Sight-2B-4bit", revision: "s1ght", supportsImages: true)
    }

    // MARK: - Reading the task

    @Test("A task that was never set up is not in the list, and is off, with the default settings and no runs")
    func defaults() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await model.reload()
        #expect(!model.isOrganizerAdded)
        #expect(model.taskRows.isEmpty)
        #expect(model.detail == nil)
        #expect(model.organizerOffer == "Add the screenshot organizer")
        #expect(model.settings == OrganizerSettings())
        #expect(model.runs.isEmpty)
        #expect(model.runRows.isEmpty)
        #expect(model.agent == .notInstalled)
        #expect(model.status.tone == .off)
        #expect(model.status.text == "Off")
        #expect(model.problem == nil)
        #expect(model.activeRun == nil)
        // Nothing is said about models before the catalog has answered.
        #expect(model.modelNote == nil)
        #expect(model.selectedModel == nil)
        #expect(model.modelOptions.isEmpty)
        #expect(model.selectedTrigger == "save")
        #expect(
            model.triggerOptions.map(\.label) == [
                "As each screenshot is saved", "Every 5 minutes", "Every 15 minutes", "Every hour", "Every day",
            ]
        )
        #expect(model.triggerOptions.map(\.id) == ["save", "5", "15", "60", "1440"])
        #expect(model.uncertainOptions.map(\.id) == ["review", "leave"])
        #expect(model.uncertainOptions[0].label.contains("Needs Review"))
        #expect(model.confidenceLabel == "60%")
    }

    @Test("It is added from the window's offer, off, with its usual folders, and is then in the list")
    func added() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await model.reload()
        await model.addOrganizer()
        #expect(model.isOrganizerAdded)
        #expect(model.selectedID == ScreenshotOrganizerTask.identifier)
        #expect(model.editor == nil)
        #expect(model.problem == nil)
        #expect(FileManager.default.fileExists(atPath: fixture.task.paths.settingsFile))
        #expect(fixture.commands.installs == 0)
        // It is no longer offered.
        #expect(model.organizerOffer == nil)
        await model.addOrganizer()
        #expect(model.taskRows.count == 1)

        let row = try #require(model.taskRows.first)
        #expect(row.id == ScreenshotOrganizerTask.identifier)
        #expect(row.name == "Organize Screenshots")
        #expect(row.schedule == "As each screenshot is saved")
        #expect(row.tone == .off)
        #expect(row.status == "Off")

        let detail = try #require(model.detail)
        #expect(detail.isOrganizer)
        #expect(detail.name == "Organize Screenshots")
        #expect(detail.summary == TasksViewModel.summary)
        #expect(!detail.isActive)
        #expect(detail.canToggle && detail.canEdit && detail.canRun && !detail.isRunning)
        #expect(detail.status.tone == .off)
        #expect(detail.instructions == nil)
        #expect(detail.noRuns == TasksViewModel.noRuns)
        #expect(detail.deleteMessage.hasPrefix("Organize Screenshots will be turned off"))
        #expect(
            detail.facts.map(\.id) == ["Schedule", "Watches", "Files into", "Model"]
        )
        #expect(
            detail.facts.map(\.label) == [
                "As each screenshot is saved", "~/Desktop", "~/Desktop/Screenshots", "None chosen",
            ]
        )
    }

    @Test("It is in the list once its settings exist, however they were saved, and not after they are gone")
    func listedWhenItsSettingsExist() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        try fixture.task.save(OrganizerSettings(everyMinutes: 15))
        await model.reload()
        #expect(model.isOrganizerAdded)
        #expect(model.taskRows.map(\.id) == [ScreenshotOrganizerTask.identifier])
        #expect(model.selectedID == ScreenshotOrganizerTask.identifier)
        #expect(model.taskRows[0].schedule == "Every 15 minutes")
        model.editSelected()
        #expect(model.isShowingOrganizerSettings)
        model.cancelEditing()
        #expect(!model.isShowingOrganizerSettings)

        // Its folder is removed in the terminal while its settings are shown.
        model.editSelected()
        try FileManager.default.removeItem(atPath: fixture.task.paths.taskFolder)
        await model.reload()
        #expect(!model.isOrganizerAdded)
        #expect(!model.isShowingOrganizerSettings)
        #expect(model.settings == OrganizerSettings())
        #expect(model.taskRows.isEmpty)
        #expect(model.selected == nil)
        #expect(model.detail == nil)
    }

    @Test("Its row says what the launch agent and a run in progress say")
    func rowStates() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        try await fixture.following {
            await fixture.addOrganizer()
            await model.setEnabled(true)
            #expect(model.taskRows[0].tone == .ok)
            #expect(model.taskRows[0].status == "Active")
            #expect(model.detail?.isActive == true)

            fixture.commands.state.withLock { $0.loaded = false }
            await model.reload()
            #expect(model.taskRows[0].tone == .warning)
            #expect(model.taskRows[0].status == "On, but not running")

            fixture.commands.holdTool()
            let running = Task { await model.runNow() }
            await eventually { model.activeRun == .new && fixture.commands.toolRuns.count == 1 }
            #expect(model.taskRows[0].tone == .running)
            #expect(model.taskRows[0].status == "Running")
            #expect(model.detail?.isRunning == true)
            #expect(model.detail?.canRun == false)
            fixture.commands.releaseTool()
            await running.value
            #expect(model.taskRows[0].tone == .warning)

            // Turned off and on from the detail, as the switch does it.
            await model.setActive(false)
            #expect(model.taskRows[0].status == "Off")
            await model.setActive(true)
            #expect(model.settings.enabled)
        }
    }

    @Test("The session makes the window's model when the app has scheduled tasks, and none when it has not")
    func session() async throws {
        let fixture = try TasksFixture()
        let model = try #require(fixture.harness.session.makeTasks())
        // It follows the tasks folder, the models and the saved chats until told to stop.
        let following = Task { await model.run() }
        await eventually { model.hasLoadedModels }
        #expect(model.imageModels.map(\.ref) == [vision.ref])
        fixture.harness.catalog.finishUpdates()
        fixture.harness.library.finishChanges()
        following.cancel()
        await following.value

        let without = Harness()
        #expect(without.session.scheduler == nil)
        #expect(without.session.makeTasks() == nil)
    }

    @Test("A settings file that cannot be read is said, and the settings shown are left as they were")
    func unreadableSettings() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        try FileManager.default.createDirectory(
            atPath: fixture.task.paths.taskFolder,
            withIntermediateDirectories: true
        )
        try Data("{".utf8).write(to: URL(fileURLWithPath: fixture.task.paths.settingsFile))
        await model.reload()
        #expect(model.problem?.contains("settings.json cannot be read") == true)
        #expect(model.settings == OrganizerSettings())
        // Turning the task off cannot read the settings either. The reason stays.
        await model.setEnabled(false)
        #expect(model.problem?.contains("settings.json cannot be read") == true)
        model.dismissProblem()
        #expect(model.problem == nil)
    }

    @Test("The window follows the installed image models and the runs the tool saves")
    func follows() async throws {
        let fixture = try TasksFixture(models: [.primary, .vision, .unavailable, .imageModel])
        let model = fixture.model
        try await fixture.following {
            #expect(model.imageModels.map(\.ref) == [vision.ref])
            #expect(model.modelOptions == [TasksViewModel.Option(id: vision.ref.settingsKey, label: vision.ref.repoID)])
            #expect(model.modelNote == nil)

            await fixture.addOrganizer()
            fixture.save(fixture.run(items: [fixture.item(.organized)]))
            await fixture.store.reload()
            await eventually { model.runs.count == 1 }

            await fixture.harness.catalog.publish([.primary])
            #expect(model.imageModels.isEmpty)
            #expect(model.modelNote == "No installed model takes images. docs/adding-a-model.md says how to add one.")
        }
        // The window closed: the folder is no longer followed.
        fixture.save(fixture.run(minutesAgo: 0))
        await fixture.store.reload()
        #expect(model.runs.count == 1)
    }

    // MARK: - On and off

    @Test("Turning the task on takes the only image model, saves it with its folder and loads the launch agent")
    func enable() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        try await fixture.following {
            await model.setEnabled(true)
            #expect(model.problem == nil)
            #expect(model.settings.enabled)
            #expect(model.settings.model == vision.ref.repoID)
            #expect(model.settings.modelFolder == "/models/hub")
            #expect(model.selectedModel == vision.ref.settingsKey)
            #expect(model.agent == .loaded(running: true, pid: 42))
            #expect(model.status.tone == .ok)
            #expect(model.status.text == "On: organizes ~/Desktop as each screenshot is saved")
            let arguments = try fixture.agentArguments()
            #expect(
                arguments == [
                    TasksFixture.tool, "organize-screenshot", "--watch", "--data-folder", fixture.task.paths.dataFolder,
                ]
            )
            // What is on the Desktop already is left alone: screenshots count from now.
            let watched = fixture.task.paths.expanded("~/Desktop")
            #expect(fixture.task.state.read().since[watched] == Harness.now)

            // launchd lost the agent: the window says so.
            fixture.commands.state.withLock { $0.loaded = false }
            await model.reload()
            #expect(model.status.tone == .warning)
            #expect(model.status.text == "On, but not running. Turn it off and on again to start it.")

            await model.setEnabled(false)
            #expect(!model.settings.enabled)
            #expect(model.status.text == "Off")
            #expect(!fixture.agentExists)
            #expect(model.settings.model == vision.ref.repoID)
        }
    }

    @Test("Turning the task on without a model to use says which is missing, and turns nothing on")
    func enableNeedsAModel() async throws {
        // The catalog has not answered yet.
        let unloaded = try TasksFixture()
        await unloaded.model.setEnabled(true)
        #expect(unloaded.model.problem == "Choose a model for the task first.")
        #expect(!unloaded.model.settings.enabled)
        #expect(unloaded.commands.calls.allSatisfy { $0.dropFirst().first == "print" })

        // No installed model takes images.
        let none = try TasksFixture(models: [.primary])
        try await none.following {
            await none.model.setEnabled(true)
            #expect(
                none.model.problem == "No installed model takes images. docs/adding-a-model.md says how to add one."
            )
        }

        // Two do, and none was chosen.
        let two = try TasksFixture(models: [vision, sight])
        try await two.following {
            #expect(two.model.modelNote == "Choose the model that looks at each screenshot.")
            await two.model.setEnabled(true)
            #expect(two.model.problem == "Choose the model that looks at each screenshot.")
            #expect(!two.model.settings.enabled)

            // The one chosen is used.
            await two.model.setModel(sight.ref.settingsKey)
            #expect(two.model.modelNote == nil)
            await two.model.setEnabled(true)
            #expect(two.model.problem == nil)
            #expect(two.model.settings.enabled)
            #expect(two.model.settings.model == sight.ref.repoID)

            // It was removed from the Mac since.
            await two.harness.catalog.publish([vision])
            #expect(two.model.modelNote == "\(sight.ref.repoID) is not installed any more. Choose another model.")
            #expect(two.model.selectedModel == nil)
            await two.model.setEnabled(true)
            #expect(two.model.problem == "\(sight.ref.repoID) is not installed any more. Choose another model.")
        }
    }

    @Test("A launch agent that cannot be loaded leaves the task off and says what launchctl answered")
    func enableFails() async throws {
        let fixture = try TasksFixture()
        fixture.commands.state.withLock { $0.bootstrapStatus = 5 }
        try await fixture.following {
            await fixture.model.setEnabled(true)
            #expect(fixture.model.problem == "launchctl could not load the launch agent: Bootstrap failed: 5")
            #expect(!fixture.model.settings.enabled)
            #expect(fixture.model.status.text == "Off")
        }
    }

    // MARK: - Settings

    @Test("Each control saves its setting, and a change that changes nothing saves nothing")
    func settings() async throws {
        let fixture = try TasksFixture(models: [vision, sight])
        let (model, task) = (fixture.model, fixture.task)
        try await fixture.following {
            // Nothing was changed: nothing is written.
            await model.setInstructions("")
            await model.setTrigger("save")
            await model.setTrigger("fortnightly")
            await model.setModel("no such model")
            #expect(!FileManager.default.fileExists(atPath: task.paths.settingsFile))

            await model.setWatchedFolder(URL(fileURLWithPath: fixture.home + "/Pictures/../Shots", isDirectory: true))
            await model.setDestinationFolder(URL(fileURLWithPath: "/Volumes/Archive/Screens", isDirectory: true))
            await model.setModel(sight.ref.settingsKey)
            await model.setTrigger("15")
            await model.setMinimumConfidence(0.333)
            await model.setUncertain(.leave)
            await model.setAcceptsAnyImageName(true)
            await model.setInstructions("File anything about work under Work.")
            #expect(model.problem == nil)

            let saved = try task.settings()
            #expect(saved == model.settings)
            #expect(saved.watchedFolder == "~/Shots")
            #expect(saved.destinationFolder == "/Volumes/Archive/Screens")
            #expect(saved.model == sight.ref.repoID)
            #expect(saved.modelFolder == "/models/hub")
            #expect(saved.everyMinutes == 15)
            #expect(saved.minimumConfidence == 0.33)
            #expect(saved.uncertain == .leave)
            #expect(saved.acceptsAnyImageName)
            #expect(saved.instructions == "File anything about work under Work.")
            #expect(!saved.enabled)
            #expect(model.selectedTrigger == "15")
            #expect(model.selectedModel == sight.ref.settingsKey)
            #expect(model.confidenceLabel == "33%")
            // The task is off: nothing was asked of launchd but its state.
            #expect(fixture.commands.installs == 0)

            await model.setMinimumConfidence(1.7)
            #expect(model.settings.minimumConfidence == 1)
            await model.setMinimumConfidence(-3)
            #expect(model.settings.minimumConfidence == 0)
            await model.setTrigger("save")
            #expect(model.settings.everyMinutes == nil)
        }
    }

    @Test("Settings that cannot be used are refused with the reason, and what is saved stays")
    func refusedSettings() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await model.setDestinationFolder(URL(fileURLWithPath: fixture.home, isDirectory: true))
        #expect(model.problem?.hasPrefix("The watched folder cannot be inside the destination folder") == true)
        #expect(model.settings.destinationFolder == "~/Desktop/Screenshots")
        #expect(!FileManager.default.fileExists(atPath: fixture.task.paths.settingsFile))
        // A change that works clears the reason.
        await model.setAcceptsAnyImageName(true)
        #expect(model.problem == nil)
    }

    @Test("A model in two folders is offered once for each, named with its folder")
    func modelsInTwoFolders() async throws {
        var copy = vision
        copy.ref.sourceFolder = "/external/models"
        let fixture = try TasksFixture(models: [vision, copy])
        let model = fixture.model
        try await fixture.following {
            #expect(
                model.modelOptions.map(\.label) == [
                    "\(vision.ref.repoID) (/models/hub)", "\(vision.ref.repoID) (/external/models)",
                ]
            )
            await model.setModel(copy.ref.settingsKey)
            #expect(model.settings.modelFolder == "/external/models")
            #expect(model.selectedModel == copy.ref.settingsKey)
            // The folder it was in is gone: the same repository elsewhere is the one meant.
            await fixture.harness.catalog.publish([vision])
            #expect(model.selectedModel == vision.ref.settingsKey)
            #expect(model.modelNote == nil)
        }
    }

    @Test("An interval set in the terminal is offered beside the usual ones, each in words")
    func intervals() async throws {
        let fixture = try TasksFixture()
        try fixture.task.save(OrganizerSettings(everyMinutes: 7))
        await fixture.model.reload()
        #expect(fixture.model.selectedTrigger == "7")
        #expect(fixture.model.triggerOptions.map(\.id) == ["save", "5", "7", "15", "60", "1440"])
        #expect(TasksViewModel.interval(1) == "Every minute")
        #expect(TasksViewModel.interval(7) == "Every 7 minutes")
        #expect(TasksViewModel.interval(60) == "Every hour")
        #expect(TasksViewModel.interval(120) == "Every 2 hours")
        #expect(TasksViewModel.interval(1440) == "Every day")
    }

    @Test("While the task is on, a new schedule loads the agent again and a new watched folder starts from now")
    func changesWhileOn() async throws {
        let fixture = try TasksFixture()
        let (model, task) = (fixture.model, fixture.task)
        try FileManager.default.createDirectory(atPath: fixture.home + "/Shots", withIntermediateDirectories: true)
        try await fixture.following {
            await model.setEnabled(true)
            #expect(fixture.commands.installs == 1)

            // What the tool reads for itself needs nothing of launchd.
            await model.setInstructions("Keep receipts together.")
            await model.setMinimumConfidence(0.8)
            #expect(fixture.commands.installs == 1)

            await model.setTrigger("60")
            #expect(fixture.commands.installs == 2)
            let arguments = try fixture.agentArguments()
            #expect(arguments.contains("--new"))
            #expect(model.status.text == "On: organizes ~/Desktop every hour")

            // Another folder: the agent runs the same thing, and is loaded again all the
            // same, since a watcher watches the folder it was started with. The folder's
            // screenshots count as new from now.
            let shots = task.paths.expanded("~/Shots")
            #expect(task.state.read().since[shots] == nil)
            await model.setWatchedFolder(URL(fileURLWithPath: fixture.home + "/Shots", isDirectory: true))
            #expect(fixture.commands.installs == 3)
            let unchanged = try fixture.agentArguments()
            #expect(unchanged == arguments)
            #expect(task.state.read().since[shots] == Harness.now)
            #expect(model.status.text == "On: organizes ~/Shots every hour")
            #expect(model.problem == nil)
        }
    }

    // MARK: - Runs

    @Test("Run Now starts the tool on what is new, one run at a time, and reads the runs when it ends")
    func runNow() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await fixture.addOrganizer()
        fixture.commands.holdTool()
        let running = Task { await model.runNow(.new) }
        await eventually { model.activeRun == .new && fixture.commands.toolRuns.count == 1 }
        // A second click while one is under way starts nothing.
        await model.runNow(.existing)
        #expect(fixture.commands.toolRuns.count == 1)
        fixture.save(fixture.run(trigger: .app, items: [fixture.item(.organized)]))
        fixture.commands.releaseTool()
        await running.value
        #expect(model.activeRun == nil)
        #expect(model.runs.count == 1)
        #expect(model.problem == nil)
        #expect(
            fixture.commands.toolRuns == [
                [
                    TasksFixture.tool, "organize-screenshot", "--new", "--started-by", "app",
                    "--data-folder", fixture.task.paths.dataFolder,
                ]
            ]
        )
    }

    @Test("Organizing what is already there starts the tool on every screenshot, in the app's usual data folder")
    func organizeExisting() async throws {
        let fixture = try TasksFixture(usualDataFolder: true)
        // A screenshot failed: that is in the runs, and is not the window's to say.
        fixture.commands.state.withLock { $0.toolStatus = 1 }
        await fixture.addOrganizer()
        await fixture.model.runNow(.existing)
        #expect(fixture.model.problem == nil)
        #expect(
            fixture.commands.toolRuns == [
                [TasksFixture.tool, "organize-screenshot", "--existing", "--started-by", "app"]
            ]
        )
    }

    @Test("A task in a home folder that is not the user's tells the tool so, for a run and for the launch agent")
    func ownHome() async throws {
        let fixture = try TasksFixture(usualDataFolder: true, ownHome: true)
        try await fixture.following {
            await fixture.addOrganizer()
            await fixture.model.runNow(.new)
            #expect(
                fixture.commands.toolRuns == [
                    [TasksFixture.tool, "organize-screenshot", "--new", "--started-by", "app", "--home", fixture.home]
                ]
            )
            await fixture.model.setEnabled(true)
            let agent = try fixture.agentArguments()
            #expect(agent == [TasksFixture.tool, "organize-screenshot", "--watch", "--home", fixture.home])
        }
    }

    @Test("A run with no model to use is refused in the window's words, and the tool is not started")
    func runNeedsAModel() async throws {
        let two = try TasksFixture(models: [vision, sight])
        try await two.following {
            await two.addOrganizer()
            await two.model.runNow(.new)
            #expect(two.model.problem == "Choose the model that looks at each screenshot.")
            #expect(two.model.activeRun == nil)
            #expect(two.commands.toolRuns.isEmpty)

            // With one chosen, the run starts.
            await two.model.setModel(sight.ref.settingsKey)
            await two.model.runNow(.existing)
            #expect(two.model.problem == nil)
            #expect(two.commands.toolRuns.count == 1)
        }
    }

    @Test("A tool that could not be started is said")
    func toolMissing() async throws {
        let fixture = try TasksFixture()
        fixture.commands.state.withLock { $0.toolStatus = -1 }
        await fixture.addOrganizer()
        await fixture.model.runNow(.new)
        #expect(fixture.model.activeRun == nil)
        #expect(fixture.model.problem?.hasPrefix("The run could not be started.") == true)
    }

    @Test("A run opens and closes, and clearing removes every run")
    func toggleAndClear() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        let first = fixture.run(minutesAgo: 5, items: [fixture.item(.organized)])
        let second = fixture.run(minutesAgo: 1, items: [fixture.item(.review)])
        await fixture.addOrganizer()
        fixture.save(first)
        fixture.save(second)
        await model.reload()
        #expect(model.runRows.map(\.id) == [second.id, first.id])
        #expect(model.runRows.allSatisfy { !$0.isExpanded })

        model.toggleRun(first.id)
        model.toggleRun(UUID())
        #expect(model.expandedRuns == [first.id])
        #expect(model.runRows.map(\.isExpanded) == [false, true])
        model.toggleRun(first.id)
        #expect(model.expandedRuns.isEmpty)

        model.toggleRun(second.id)
        await model.clearRuns()
        #expect(model.runs.isEmpty)
        #expect(model.expandedRuns.isEmpty)
        #expect(fixture.task.runs.runs().isEmpty)
    }

    @Test("A filed screenshot and the destination folder are shown in the Finder")
    func reveal() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        let run = fixture.run(items: [
            fixture.item(.organized),
            fixture.item(.left, filed: nil),
            fixture.item(.planned),
        ])
        await fixture.addOrganizer()
        fixture.save(run)
        await model.reload()

        model.reveal(run: run.id, item: 0)
        model.reveal(run: run.id, item: 1)
        model.reveal(run: run.id, item: 2)
        model.reveal(run: run.id, item: 9)
        model.reveal(run: UUID(), item: 0)
        let filed = fixture.home + "/Desktop/Screenshots/Maps and Routes/Portland Family Route.png"
        #expect(fixture.harness.revealed.all.map(\.path) == [filed])

        model.revealDestination()
        #expect(fixture.harness.revealed.all.last?.path == fixture.task.paths.expanded("~/Desktop/Screenshots"))
    }

    // MARK: - What a run looks like

    @Test("A run of one screenshot is named by where the screenshot went")
    func oneScreenshot() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await fixture.addOrganizer()
        fixture.save(fixture.run(items: [fixture.item(.organized, message: "A move that was cut short was finished.")]))
        await model.reload()
        let run = try #require(model.runRows.first)
        #expect(run.title == "Maps and Routes / Portland Family Route.png")
        #expect(plain(run.detail) == "Today 11:05 AM · On save · Vision-4B-4bit")
        #expect(run.tone == .ok)
        let item = try #require(run.items.first)
        #expect(item.source == "Screenshot 2026-11-18 at 11.05.00.png")
        #expect(item.result == "Maps and Routes / Portland Family Route.png")
        #expect(item.tone == .ok)
        #expect(item.canReveal)
        #expect(
            item.details.map(\.id) == ["Category", "Name", "Confidence", "Reason", "Moved to", "Note", "Took"]
        )
        #expect(
            item.details.map(\.label) == [
                "Maps and Routes", "Portland Family Route", "92%", "A map with a driving route.",
                "~/Desktop/Screenshots/Maps and Routes/Portland Family Route.png",
                "A move that was cut short was finished.", "6.4 s",
            ]
        )
    }

    @Test("Each way a screenshot can end has its own words and tone")
    func outcomes() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        let name = "Screenshot 2026-11-18 at 11.05.00.png"
        let items = [
            fixture.item(.review, filed: "Needs Review/\(name)"),
            fixture.item(.left, filed: nil),
            fixture.item(.planned),
            fixture.item(
                .failed,
                category: nil,
                name: nil,
                confidence: nil,
                reason: "",
                filed: nil,
                message: "It could not be opened as an image. It may be damaged.",
                seconds: nil
            ),
            fixture.item(.failed, category: nil, name: nil, confidence: nil, reason: nil, filed: nil, seconds: nil),
        ]
        await fixture.addOrganizer()
        for (index, item) in items.enumerated() {
            fixture.save(fixture.run(minutesAgo: Double(10 - index), items: [item]))
        }
        await model.reload()
        let rows = Array(model.runRows.reversed())
        #expect(
            rows.map(\.title) == [
                "Needs Review / \(name)",
                "Left where it is: the model was not sure",
                "Would be Maps and Routes / Portland Family Route.png",
                "It could not be opened as an image. It may be damaged.",
                // Nothing was said of why: the file's name stands for it.
                name,
            ]
        )
        #expect(rows.map(\.tone) == [.warning, .warning, .ok, .error, .error])
        #expect(rows.map { $0.items[0].tone } == [.warning, .warning, .ok, .error, .error])
        #expect(rows.map { $0.items[0].canReveal } == [true, false, false, false, false])
        #expect(rows[2].items[0].details.map(\.id).contains("Would move to"))
        // A failure's reason is its result, and is not repeated as a note. An empty reason
        // of the model's is left out.
        #expect(rows[3].items[0].details.isEmpty)
        #expect(rows[4].items[0].details.isEmpty)
    }

    @Test("A run of several screenshots is counted, and takes the tone of the worst of them")
    func severalScreenshots() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        await fixture.addOrganizer()
        fixture.save(
            fixture.run(
                minutesAgo: 3,
                trigger: .schedule,
                items: [
                    fixture.item(.organized), fixture.item(.organized), fixture.item(.review),
                    fixture.item(.left, filed: nil), fixture.item(.planned),
                    fixture.item(.failed, filed: nil, message: "It could not be read."),
                ]
            )
        )
        fixture.save(
            fixture.run(minutesAgo: 2, trigger: .manual, items: [fixture.item(.organized), fixture.item(.left)])
        )
        fixture.save(
            fixture.run(
                minutesAgo: 1,
                trigger: .app,
                model: nil,
                items: [fixture.item(.organized), fixture.item(.organized)]
            )
        )
        await model.reload()
        let rows = model.runRows
        #expect(
            rows[2].title == "6 screenshots: 2 organized, 1 to review, 1 left where it was, 1 would be moved, 1 failed"
        )
        #expect(rows[2].tone == .error)
        #expect(plain(rows[2].detail) == "Today 11:03 AM · On schedule · Vision-4B-4bit")
        #expect(rows[1].title == "2 screenshots: 1 organized, 1 left where it was")
        #expect(rows[1].tone == .warning)
        #expect(plain(rows[1].detail) == "Today 11:04 AM · From the terminal · Vision-4B-4bit")
        #expect(rows[0].title == "2 screenshots: 2 organized")
        #expect(rows[0].tone == .ok)
        #expect(plain(rows[0].detail) == "Today 11:05 AM · From the app")
    }

    @Test("A run that could not start, one under way and one cut short each say so")
    func unfinishedRuns() async throws {
        let fixture = try TasksFixture()
        let model = fixture.model
        let problem = "No installed model takes images. docs/adding-a-model.md says how to add one."
        await fixture.addOrganizer()
        fixture.save(fixture.run(minutesAgo: 60 * 24 * 8, model: nil, problem: problem, repeats: 3))
        fixture.save(fixture.run(minutesAgo: 60 * 24, model: nil, items: []))
        fixture.save(fixture.run(minutesAgo: 45, ended: false, items: []))
        fixture.save(
            fixture.run(minutesAgo: 40, ended: false, items: [fixture.item(.organized), fixture.item(.organized)])
        )
        fixture.save(fixture.run(minutesAgo: 2, ended: false, items: []))
        fixture.save(
            fixture.run(minutesAgo: 1, ended: false, items: [fixture.item(.organized), fixture.item(.organized)])
        )
        await model.reload()
        let rows = Array(model.runRows.reversed())

        #expect(rows[0].title == problem)
        #expect(rows[0].tone == .error)
        #expect(plain(rows[0].detail) == "Nov 10, 11:06 AM · On save · 3 times in a row")

        #expect(rows[1].title == "Nothing was organized")
        #expect(rows[1].tone == .ok)
        #expect(plain(rows[1].detail) == "Yesterday 11:06 AM · On save")

        // Began long ago and never ended: the tool was stopped in the middle.
        #expect(rows[2].title == "Nothing was organized")
        #expect(rows[2].tone == .warning)
        #expect(plain(rows[2].detail) == "Today 10:21 AM · On save · Vision-4B-4bit · cut short")
        #expect(rows[3].title == "2 screenshots: 2 organized")
        #expect(rows[3].tone == .warning)

        #expect(rows[4].title == "Starting…")
        #expect(rows[4].tone == .running)
        #expect(plain(rows[4].detail) == "Today 11:04 AM · On save · Vision-4B-4bit · under way")
        #expect(rows[5].tone == .running)
    }
}
