import AppKit
import Foundation
import ScreenshotOrganizer

/// The Tasks window, for a renderer that draws it itself.
///
/// It holds a `TasksViewModel` for as long as the renderer's window is open. Every label
/// and every formatted value in the snapshot is the view model's own: nothing is worked
/// out again here or in the renderer. The tasks themselves are run by the app's scheduler,
/// which this window only reads: closing it stops nothing.
///
/// A task's instructions are the user's own words, and a run of the screenshot organizer
/// says what a screenshot showed (its category, its new name, the model's reason). Both
/// are kept in the app's data folder and shown to the user here. They go to the window and
/// nowhere else: not to a log, and not into the metrics.
@MainActor
final class ElectronTasks {
    typealias Object = [String: Any]

    /// What the folder chooser is open for.
    private enum Choosing: String {
        case watchedFolder, destinationFolder, taskFolder
    }

    private let session: AppSession
    private let snapshots: SurfaceSnapshots
    /// Opens a saved chat in a window, or brings the window that shows it forward.
    private let openChat: @MainActor (UUID) -> Void
    private var model: TasksViewModel?
    /// The model following the tasks folder, the catalog and the saved chats while the
    /// window is open.
    private var watch: Task<Void, Never>?
    private var panel: NSOpenPanel?
    private var choosing: Choosing?

    init(session: AppSession, emit: @escaping ElectronSurfaces.Emit, openChat: @escaping @MainActor (UUID) -> Void) {
        self.session = session
        self.openChat = openChat
        snapshots = SurfaceSnapshots(surface: "tasks", emit: emit)
    }

    // MARK: The window

    private func open() {
        guard model == nil, let model = session.makeTasks() else { return }
        model.openChat = openChat
        self.model = model
        watch = Task { await model.run() }
    }

    private func close() {
        guard model != nil else { return }
        watch?.cancel()
        watch = nil
        panel?.cancel(nil)
        model = nil
        snapshots.forget()
    }

    // MARK: Commands

    func handle(_ command: String, _ args: SurfaceArguments) async throws -> Any {
        switch command {
        case "tasks.open":
            open()
            return NSNull()
        case "tasks.close":
            close()
            return NSNull()
        default:
            break
        }
        guard let model else { throw SurfaceError.closed }
        switch command {
        case "tasks.snapshot":
            return snapshots.read { makeSnapshot(model) }
        case "tasks.select":
            await model.select(try args.string("id"))
        case "tasks.dismissProblem":
            model.dismissProblem()

        // The form a scheduled task is made and edited in.
        case "tasks.new":
            model.newTask()
        case "tasks.addOrganizer":
            await model.addOrganizer()
        case "tasks.edit":
            model.editSelected()
        case "tasks.cancelEdit":
            panel?.cancel(nil)
            model.cancelEditing()
        case "tasks.submit":
            await model.submit()
        case "tasks.setDraftName":
            model.setDraftName(try args.string("text"))
        case "tasks.setDraftInstructions":
            model.setDraftInstructions(try args.string("text"))
        case "tasks.setDraftModel":
            model.setDraftModel(try args.string("id"))
        case "tasks.setDraftMode":
            model.setDraftMode(try args.string("id"))
        case "tasks.setDraftCadence":
            model.setDraftCadence(try args.string("id"))
        case "tasks.setDraftMinute":
            model.setDraftMinute(try args.int("minute"))
        case "tasks.setDraftInterval":
            model.setDraftInterval(try args.int("minutes"))
        case "tasks.setDraftCron":
            model.setDraftCron(try args.string("text"))
        case "tasks.setDraftTime":
            model.setDraftTime(try args.string("time"))
        case "tasks.setDraftDay":
            model.setDraftDay(try args.string("id"))
        case "tasks.chooseDraftFolder":
            choose(.taskFolder, for: model)
        case "tasks.clearDraftFolder":
            model.setDraftFolder(nil)
        case "tasks.setDraftFolderPath":
            // Only the main process sends this and the two like it below, for a folder it
            // resolved itself.
            model.setDraftFolder(try args.path("path"))

        // The selected task.
        case "tasks.setActive":
            await model.setActive(try args.bool("on"))
        case "tasks.runNow":
            // The command returns at once. The snapshot says a run is under way, and the
            // run shows in the list as it is saved.
            Task { await model.runNow() }
        case "tasks.organizeExisting":
            Task { await model.runNow(.existing) }
        case "tasks.delete":
            await model.deleteSelected()
        case "tasks.clearRuns":
            await model.clearRuns()
        case "tasks.openRun":
            model.openRun(try args.uuid("id"))
        case "tasks.toggleRun":
            model.toggleRun(try args.uuid("id"))
        case "tasks.revealItem":
            model.reveal(run: try args.uuid("run"), item: try args.int("index"))
        case "tasks.revealDestination":
            model.revealDestination()

        // The screenshot organizer's settings.
        case "tasks.chooseWatchedFolder":
            choose(.watchedFolder, for: model)
        case "tasks.chooseDestinationFolder":
            choose(.destinationFolder, for: model)
        case "tasks.setWatchedFolderPath":
            await model.setWatchedFolder(try args.path("path"))
        case "tasks.setDestinationFolderPath":
            await model.setDestinationFolder(try args.path("path"))
        case "tasks.setModel":
            await model.setModel(try args.string("id"))
        case "tasks.setTrigger":
            await model.setTrigger(try args.string("id"))
        case "tasks.setMinimumConfidence":
            await model.setMinimumConfidence(try args.double("value"))
        case "tasks.setUncertain":
            guard let uncertain = OrganizerSettings.Uncertain(rawValue: try args.string("id")) else {
                throw SurfaceError.badArguments
            }
            await model.setUncertain(uncertain)
        case "tasks.setAcceptsAnyImageName":
            await model.setAcceptsAnyImageName(try args.bool("on"))
        case "tasks.setInstructions":
            await model.setInstructions(try args.string("text"))
        default:
            throw SurfaceError.unknownCommand
        }
        return NSNull()
    }

    // MARK: Folder chooser

    /// Shows the system's folder chooser. The command that asked returns at once: the
    /// renderer goes on working while the panel is up, and never sees a path it did not
    /// get from the snapshot.
    private func choose(_ purpose: Choosing, for model: TasksViewModel) {
        guard panel == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message =
            switch purpose {
            case .watchedFolder: "Choose the folder your screenshots are saved to."
            case .destinationFolder:
                "Choose the folder to file screenshots in. A folder is made in it for each category."
            case .taskFolder: "Choose the folder the task works in."
            }
        self.panel = panel
        choosing = purpose
        snapshots.changed()
        panel.begin { [weak self] response in
            guard let self else { return }
            self.panel = nil
            choosing = nil
            // Where the chooser was is not kept (docs/spec/privacy-and-storage.md).
            session.environment.preferences.forgetOpenPanelFolder()
            snapshots.changed()
            guard response == .OK, self.model === model, let folder = panel.url else { return }
            Task {
                switch purpose {
                case .watchedFolder: await model.setWatchedFolder(folder)
                case .destinationFolder: await model.setDestinationFolder(folder)
                case .taskFolder: model.setDraftFolder(folder)
                }
            }
        }
    }

    // MARK: Snapshot

    private func options(_ options: [TasksViewModel.Option]) -> [Object] {
        options.map { ["id": $0.id, "label": $0.label] }
    }

    private func facts(_ facts: [TasksViewModel.Option]) -> [Object] {
        facts.map { ["label": $0.id, "value": $0.label] }
    }

    private func makeSnapshot(_ model: TasksViewModel) -> Object {
        var snapshot: Object = [
            "surface": "tasks",
            "version": session.environment.appVersion,
            "appearance": session.environment.preferences.appearance.rawValue,
            "heading": TasksViewModel.heading,
            "whileOpen": TasksViewModel.whileOpen,
            "empty": ["title": TasksViewModel.emptyTitle, "detail": TasksViewModel.emptyDetail],
            "tasks": model.taskRows.map { row -> Object in
                [
                    "id": row.id, "name": row.name, "schedule": row.schedule, "tone": row.tone.rawValue,
                    "status": row.status,
                ]
            },
        ]
        snapshot["organizerOffer"] = model.organizerOffer
        snapshot["problem"] = model.problem
        snapshot["choosing"] = choosing?.rawValue
        snapshot["selected"] = model.detail?.id
        snapshot["detail"] = model.detail.map(detail)
        snapshot["form"] = model.form.map(form)
        if model.isShowingOrganizerSettings { snapshot["organizer"] = organizer(model) }
        return snapshot
    }

    private func detail(_ detail: TasksViewModel.Detail) -> Object {
        var object: Object = [
            "id": detail.id,
            "kind": detail.isOrganizer ? "screenshots" : "instructions",
            "name": detail.name,
            "active": detail.isActive,
            "canToggle": detail.canToggle,
            "status": ["tone": detail.status.tone.rawValue, "text": detail.status.text],
            "facts": facts(detail.facts),
            "running": detail.isRunning,
            "canRun": detail.canRun,
            "canEdit": detail.canEdit,
            "deleteMessage": detail.deleteMessage,
            "noRuns": detail.noRuns,
            "runs": detail.runs.map { run -> Object in
                [
                    "id": run.id.uuidString,
                    "title": run.title,
                    "detail": run.detail,
                    "tone": run.tone.rawValue,
                    "canOpen": run.canOpen,
                    "expanded": run.isExpanded,
                    "items": run.items.map { item -> Object in
                        [
                            "source": item.source,
                            "tone": item.tone.rawValue,
                            "result": item.result,
                            "details": facts(item.details),
                            "canReveal": item.canReveal,
                        ]
                    },
                ]
            },
        ]
        object["summary"] = detail.summary
        object["instructions"] = detail.instructions
        return object
    }

    private func form(_ form: TasksViewModel.Form) -> Object {
        var object: Object = [
            "title": form.title,
            "submitTitle": form.submitTitle,
            "canSubmit": form.canSubmit,
            "name": form.name,
            "namePlaceholder": TasksViewModel.namePlaceholder,
            "instructions": form.instructions,
            "instructionsPlaceholder": TasksViewModel.instructionsPlaceholder,
            "model": form.model,
            "models": options(form.models),
            "cadence": form.cadence,
            "cadences": options(form.cadences),
            "days": options(form.days),
            "cronPlaceholder": TasksViewModel.cronPlaceholder,
            "scheduleNote": form.scheduleNote,
            "mode": form.mode,
            "modes": options(form.modes),
            "canClearFolder": form.canClearFolder,
            "folderNote": form.folderNote,
        ]
        object["hint"] = form.hint
        object["modelNote"] = form.modelNote
        object["time"] = form.time
        object["day"] = form.day
        object["minute"] = form.minute
        object["interval"] = form.interval
        object["cron"] = form.cron
        object["scheduleProblem"] = form.scheduleProblem
        object["folder"] = form.folder
        return object
    }

    /// The screenshot organizer's settings, while their dialog is open.
    private func organizer(_ model: TasksViewModel) -> Object {
        var settings: Object = [
            "title": TasksViewModel.title,
            "watchedFolder": model.settings.watchedFolder,
            "destinationFolder": model.settings.destinationFolder,
            "models": options(model.modelOptions),
            "trigger": model.selectedTrigger,
            "triggers": model.triggerOptions.map { ["id": $0.id, "label": $0.label] },
            "minimumConfidence": model.settings.minimumConfidence,
            "confidenceLabel": model.confidenceLabel,
            "uncertain": model.settings.uncertain.rawValue,
            "uncertainOptions": options(model.uncertainOptions),
            "acceptsAnyImageName": model.settings.acceptsAnyImageName,
            "instructions": model.settings.instructions,
        ]
        settings["model"] = model.selectedModel
        settings["modelNote"] = model.modelNote
        return settings
    }
}
