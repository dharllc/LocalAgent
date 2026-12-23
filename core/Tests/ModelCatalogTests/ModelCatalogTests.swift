import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// The catalog actor, driven with a fake watcher and a stub scan.
@Suite struct ModelCatalogTests {
    private let folderA = URL(fileURLWithPath: "/models/a", isDirectory: true)
    private let folderB = URL(fileURLWithPath: "/models/b", isDirectory: true)
    private let watcher = FakeWatcher()
    private let stub = ScanStub([descriptor("org/one")])

    private func makeCatalog(
        folders: [URL]? = nil,
        quietPeriod: Duration = .milliseconds(100),
        maximumDelay: Duration = .seconds(60)
    ) -> ModelCatalog {
        ModelCatalog(
            folders: folders ?? [folderA],
            isArchitectureSupported: { _ in true },
            watcher: watcher,
            quietPeriod: quietPeriod,
            maximumDelay: maximumDelay,
            scan: stub.scan
        )
    }

    private func makeCatalog(
        quietPeriod: Duration = .milliseconds(100),
        isArchitectureSupported: @escaping @Sendable (String) async -> Bool
    ) -> ModelCatalog {
        ModelCatalog(
            folders: [folderA],
            isArchitectureSupported: isArchitectureSupported,
            watcher: watcher,
            quietPeriod: quietPeriod,
            maximumDelay: .seconds(60),
            scan: stub.scan
        )
    }

    private let older = [descriptor("org/older", modelType: "one")]
    private let newer = [descriptor("org/newer", modelType: "two")]

    /// A catalog whose architecture questions wait at `gate`, with a subscriber already
    /// holding the first, empty list. An empty scan asks nothing, so it is not held.
    private func makeGatedCatalog(
        _ gate: ArchitectureGate,
        quietPeriod: Duration = .milliseconds(100)
    ) async -> (ModelCatalog, Collector<[ModelDescriptor]>) {
        stub.setResult([])
        let catalog = makeCatalog(quietPeriod: quietPeriod, isArchitectureSupported: gate.isSupported)
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values == [[]] })
        return (catalog, updates)
    }

    // MARK: - Folders and scanning

    @Test func watchesItsFoldersFromTheStartWithoutScanning() async {
        let catalog = makeCatalog(folders: [folderA, folderB, URL(fileURLWithPath: "/models/x/../a")])
        #expect(await catalog.folders() == [folderA, folderB])
        #expect(watcher.watched == [[folderA, folderB]])
        #expect(stub.count == 0)
    }

    @Test func modelsScansOnceThenServesTheCachedList() async {
        let catalog = makeCatalog()
        #expect(await catalog.models() == [descriptor("org/one")])
        #expect(await catalog.models() == [descriptor("org/one")])
        #expect(stub.count == 1)
        #expect(stub.scannedFolders == [[folderA]])
    }

    @Test func anEmptyScanIsCachedToo() async {
        stub.setResult([])
        let catalog = makeCatalog()
        #expect(await catalog.models().isEmpty)
        #expect(await catalog.models().isEmpty)
        #expect(stub.count == 1)
    }

    @Test func refreshScansEveryTimeAndUpdatesTheCache() async {
        let catalog = makeCatalog()
        #expect(await catalog.refresh() == [descriptor("org/one")])
        stub.setResult([descriptor("org/one"), descriptor("org/two")])
        #expect(await catalog.models() == [descriptor("org/one")])
        #expect(await catalog.refresh() == [descriptor("org/one"), descriptor("org/two")])
        #expect(await catalog.models() == [descriptor("org/one"), descriptor("org/two")])
        #expect(stub.count == 2)
    }

    @Test func setFoldersRescansAndWatchesTheNewSet() async {
        let catalog = makeCatalog()
        _ = await catalog.models()
        stub.setResult([descriptor("org/two")])

        await catalog.setFolders([folderB, folderB, folderA])

        #expect(await catalog.folders() == [folderB, folderA])
        #expect(watcher.watched == [[folderA], [folderB, folderA]])
        #expect(stub.scannedFolders == [[folderA], [folderB, folderA]])
        #expect(await catalog.models() == [descriptor("org/two")])
        #expect(stub.count == 2)
    }

    @MainActor
    @Test func scanningDoesNotRunOnTheMainThread() async {
        MainActor.preconditionIsolated()
        let catalog = makeCatalog()
        _ = await catalog.refresh()
        _ = await catalog.models()
        await catalog.setFolders([folderB])
        #expect(stub.count == 2)
        #expect(!stub.ranOnMainThread)
    }

    // MARK: - Updates

    @Test func updatesEmitsTheCurrentListImmediatelyScanningIfNeeded() async {
        let catalog = makeCatalog()
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values == [[descriptor("org/one")]] })
        #expect(stub.count == 1)

        // A later subscriber gets the cached list without another scan.
        let late = Collector(await catalog.updates())
        #expect(await eventually { late.values == [[descriptor("org/one")]] })
        #expect(stub.count == 1)
    }

    @Test func updatesEmitsOnlyWhenAScanFindsAChange() async throws {
        let catalog = makeCatalog()
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values.count == 1 })

        // Nothing changed: no emission.
        await catalog.refresh()
        await catalog.setFolders([folderA])
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values.count == 1)

        stub.setResult([descriptor("org/one"), descriptor("org/two")])
        await catalog.refresh()
        #expect(await eventually { updates.values.count == 2 })

        stub.setResult([])
        await catalog.setFolders([folderB])
        #expect(await eventually { updates.values.count == 3 })

        #expect(updates.values == [[descriptor("org/one")], [descriptor("org/one"), descriptor("org/two")], []])
    }

    @Test func everySubscriberGetsEveryChange() async {
        let catalog = makeCatalog()
        let first = Collector(await catalog.updates())
        let second = Collector(await catalog.updates())
        #expect(await eventually { first.values.count == 1 && second.values.count == 1 })
        #expect(await catalog.subscriberCount == 2)

        stub.setResult([])
        await catalog.refresh()
        #expect(await eventually { first.values.count == 2 && second.values.count == 2 })
        #expect(first.values == [[descriptor("org/one")], []])
        #expect(second.values == first.values)
    }

    @Test func aSubscriberThatStopsListeningIsForgotten() async {
        let catalog = makeCatalog()
        let staying = Collector(await catalog.updates())
        let leaving = Collector(await catalog.updates())
        #expect(await eventually { staying.values.count == 1 && leaving.values.count == 1 })
        #expect(await catalog.subscriberCount == 2)

        leaving.cancel()
        #expect(await eventually { await catalog.subscriberCount == 1 })
        #expect(await eventually { leaving.isFinished })

        // The remaining subscriber is unaffected.
        stub.setResult([])
        await catalog.refresh()
        #expect(await eventually { staying.values.count == 2 })
        #expect(leaving.values.count == 1)
    }

    @Test func aSlowSubscriberGetsTheNewestList() async {
        let catalog = makeCatalog()
        let stream = await catalog.updates()
        // Nobody is reading yet: three changes pile up behind the first emission.
        for name in ["a", "b", "c"] {
            stub.setResult([descriptor("org/\(name)")])
            await catalog.refresh()
        }
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == [descriptor("org/c")])
    }

    // MARK: - Folder changes

    @Test func aFolderChangeTriggersARescanAfterTheQuietPeriod() async {
        let catalog = makeCatalog(quietPeriod: .milliseconds(50))
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values.count == 1 })

        stub.setResult([descriptor("org/one"), descriptor("org/zed")])
        watcher.fire()

        #expect(await eventually { updates.values.count == 2 })
        #expect(updates.values.last == [descriptor("org/one"), descriptor("org/zed")])
        #expect(stub.count == 2)
        #expect(await catalog.models() == [descriptor("org/one"), descriptor("org/zed")])
    }

    @Test func aBurstOfChangesCausesOneRescan() async throws {
        let catalog = makeCatalog(quietPeriod: .milliseconds(400))
        _ = await catalog.models()
        #expect(stub.count == 1)

        for _ in 0..<20 {
            await catalog.folderDidChange()
        }
        #expect(stub.count == 1)

        #expect(await eventually { stub.count == 2 })
        try await Task.sleep(for: .milliseconds(600))
        #expect(stub.count == 2)
    }

    @Test func changesThatNeverPauseStillRescanWithinTheMaximumDelay() async throws {
        // The quiet period never elapses: a change arrives every 20 ms for as long as it takes.
        let catalog = makeCatalog(quietPeriod: .seconds(30), maximumDelay: .milliseconds(300))
        _ = await catalog.models()

        let rescanned = await eventually {
            await catalog.folderDidChange()
            try? await Task.sleep(for: .milliseconds(20))
            return stub.count >= 2
        }
        #expect(rescanned)
    }

    @Test func settingFoldersCancelsAPendingRescan() async throws {
        let catalog = makeCatalog(quietPeriod: .milliseconds(200))
        _ = await catalog.models()
        await catalog.folderDidChange()

        await catalog.setFolders([folderB])
        #expect(stub.count == 2)

        try await Task.sleep(for: .milliseconds(500))
        #expect(stub.count == 2)
    }

    @Test func changesAfterARescanStartANewQuietPeriod() async {
        let catalog = makeCatalog(quietPeriod: .milliseconds(50))
        _ = await catalog.models()
        watcher.fire()
        #expect(await eventually { stub.count == 2 })
        watcher.fire()
        #expect(await eventually { stub.count == 3 })
    }

    // MARK: - Architecture support

    @Test func marksArchitecturesTheEngineLacksThenSorts() async {
        let asked = Log<String>()
        let catalog = makeCatalog { type in
            asked.append(type)
            return type != "exotic"
        }
        var scanned = [
            descriptor("a/exotic", modelType: "exotic"),
            descriptor("b/llama", modelType: "llama"),
            descriptor("c/untyped"),
            descriptor("d/gguf", available: false, modelType: "never-asked"),
        ]
        stub.setResult(scanned)

        let models = await catalog.models()
        // The unsupported model moves below the available ones: sorting comes after the check.
        #expect(models.map(\.displayName) == ["b/llama", "c/untyped", "a/exotic", "d/gguf"])
        #expect(models.map(\.availability.isAvailable) == [true, true, false, false])
        #expect(
            models[2].availability == .unavailable(reason: "Model type \"exotic\" is not supported by the MLX engine.")
        )
        #expect(models[2].format == .mlx)
        #expect(models[3] == scanned[3])
        // Each distinct type of an available model, once.
        #expect(asked.values == ["exotic", "llama"])

        // Answers are kept: a later scan asks only about types it has not seen.
        scanned += [descriptor("e/exotic-too", modelType: "exotic"), descriptor("f/qwen", modelType: "qwen3")]
        stub.setResult(scanned)
        let later = await catalog.refresh()
        #expect(later.map(\.displayName) == ["b/llama", "c/untyped", "f/qwen", "a/exotic", "d/gguf", "e/exotic-too"])
        #expect(asked.values == ["exotic", "llama", "qwen3"])
        #expect(await catalog.models() == later)
    }

    /// What the engine says a model takes in memory is recorded on the models that can be
    /// selected, after the architecture check has decided which those are, and on image
    /// models, which cannot be selected and are loaded by the image tool.
    @Test func recordsTheMemoryTheEngineSaysAnAvailableModelTakes() async {
        let asked = Log<String>()
        var image = descriptor("e/image", available: false)
        image.format = .imageGeneration
        image.availability = .unavailable(reason: ModelScanner.imageModelReason)
        stub.setResult([
            descriptor("a/partly-on-disk", modelType: "split"),
            descriptor("b/plain", modelType: "llama"),
            descriptor("c/exotic", modelType: "exotic"),
            descriptor("d/gguf", available: false),
            image,
        ])
        let catalog = ModelCatalog(
            folders: [folderA],
            isArchitectureSupported: { $0 != "exotic" },
            memoryBytes: { model in
                asked.append(model.displayName)
                return model.modelType == "split" ? 1234 : model.isImageModel ? 5678 : nil
            },
            watcher: watcher,
            quietPeriod: .milliseconds(100),
            maximumDelay: .seconds(60),
            scan: stub.scan
        )

        let models = await catalog.models()

        #expect(models.map(\.displayName) == ["a/partly-on-disk", "b/plain", "c/exotic", "d/gguf", "e/image"])
        #expect(models.map(\.memoryBytes) == [1234, nil, nil, nil, 5678])
        #expect(asked.values == ["a/partly-on-disk", "b/plain", "e/image"])
    }

    @Test func subscribersGetTheListAfterTheArchitectureCheck() async throws {
        stub.setResult([descriptor("a/exotic", modelType: "exotic"), descriptor("b/llama", modelType: "llama")])
        let catalog = makeCatalog { $0 == "llama" }
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values.count == 1 })
        #expect(updates.values[0].map(\.displayName) == ["b/llama", "a/exotic"])
        #expect(updates.values[0].map(\.availability.isAvailable) == [true, false])

        // A rescan that finds the same thing publishes nothing, check and all.
        await catalog.refresh()
        watcher.fire()
        #expect(await eventually { stub.count == 3 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values.count == 1)
    }

    // MARK: - Overlapping scans

    @Test func anOlderScanThatFinishesLastDoesNotReplaceANewerOne() async throws {
        let gate = ArchitectureGate()
        let (catalog, updates) = await makeGatedCatalog(gate)

        // Two refreshes: each reads the folders, then waits for the engine.
        stub.setResult(older)
        let first = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one"] })
        stub.setResult(newer)
        let second = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one", "two"] })

        // The newer one finishes first.
        gate.answer(1)
        #expect(await second.value == newer)
        #expect(await eventually { updates.values == [[], newer] })

        // The older one finishes afterwards: it changes nothing, and returns the current list.
        gate.answer(0)
        #expect(await first.value == newer)
        #expect(await catalog.models() == newer)
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values == [[], newer])
        #expect(stub.count == 3)
    }

    @Test func scansThatFinishInTheOrderTheyStartedAreEachPublished() async {
        let gate = ArchitectureGate()
        let (catalog, updates) = await makeGatedCatalog(gate)

        stub.setResult(older)
        let first = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one"] })
        stub.setResult(newer)
        let second = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one", "two"] })

        gate.answer(0)
        #expect(await first.value == older)
        #expect(await eventually { updates.values == [[], older] })
        gate.answer(1)
        #expect(await second.value == newer)
        #expect(await eventually { updates.values == [[], older, newer] })
        #expect(await catalog.models() == newer)
    }

    @Test func aScanOfTheOldFoldersDoesNotPublishOnceTheFoldersAreReplaced() async throws {
        let gate = ArchitectureGate()
        let (catalog, updates) = await makeGatedCatalog(gate)

        stub.setResult(older)
        let refresh = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one"] })
        stub.setResult(newer)
        let replace = Task { await catalog.setFolders([folderB]) }
        #expect(await eventually { gate.asked == ["one", "two"] })
        #expect(await catalog.folders() == [folderB])

        // The scan of the old folders finishes first, and still must not be published.
        gate.answer(0)
        #expect(await refresh.value == [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values == [[]])

        gate.answer(1)
        await replace.value
        #expect(await eventually { updates.values == [[], newer] })
        #expect(await catalog.models() == newer)
        #expect(stub.scannedFolders == [[folderA], [folderA], [folderB]])
    }

    @Test func foldersReplacedTwiceInARowEndWithTheLastSet() async throws {
        let gate = ArchitectureGate()
        let (catalog, updates) = await makeGatedCatalog(gate)

        stub.setResult(older)
        let first = Task { await catalog.setFolders([folderB]) }
        #expect(await eventually { gate.asked == ["one"] })
        stub.setResult(newer)
        let second = Task { await catalog.setFolders([folderA, folderB]) }
        #expect(await eventually { gate.asked == ["one", "two"] })

        gate.answer(0)
        await first.value
        gate.answer(1)
        await second.value

        #expect(await catalog.folders() == [folderA, folderB])
        #expect(await catalog.models() == newer)
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values == [[], newer])
        #expect(watcher.watched.last == [folderA, folderB])
    }

    @Test func aWatcherRescanOvertakenByARefreshDoesNotPublish() async throws {
        let gate = ArchitectureGate()
        let (catalog, updates) = await makeGatedCatalog(gate, quietPeriod: .milliseconds(10))

        // A folder change starts a rescan, which waits for the engine.
        stub.setResult(older)
        watcher.fire()
        #expect(await eventually { gate.asked == ["one"] })
        // A refresh starts later and finishes first.
        stub.setResult(newer)
        let refresh = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one", "two"] })
        gate.answer(1)
        #expect(await refresh.value == newer)

        gate.answer(0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values == [[], newer])
        #expect(await catalog.models() == newer)
    }

    @Test func aSubscriberArrivingDuringAScanStartsFromThePublishedList() async throws {
        let gate = ArchitectureGate()
        stub.setResult(older)
        let catalog = makeCatalog(isArchitectureSupported: gate.isSupported)

        // Subscribing triggers the first scan, which waits for the engine.
        let subscribing = Task { Collector(await catalog.updates()) }
        #expect(await eventually { gate.asked == ["one"] })
        // Meanwhile a refresh sees newer contents and finishes first.
        stub.setResult(newer)
        let refresh = Task { await catalog.refresh() }
        #expect(await eventually { gate.asked == ["one", "two"] })
        gate.answer(1)
        #expect(await refresh.value == newer)

        // The subscriber's own scan is out of date by now: it must never see that list.
        gate.answer(0)
        let updates = await subscribing.value
        #expect(await eventually { updates.values == [newer] })
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values == [newer])
        #expect(await catalog.subscriberCount == 1)
    }

    @Test func foldersReplacedDuringTheFirstScanNeverShowSubscribersTheOldFolders() async throws {
        let gate = ArchitectureGate()
        stub.setResult(older)
        let catalog = makeCatalog(isArchitectureSupported: gate.isSupported)

        // A direct caller and a subscriber each start a first scan of the old folder.
        let listing = Task { await catalog.models() }
        #expect(await eventually { gate.asked == ["one"] })
        let subscribing = Task { Collector(await catalog.updates()) }
        #expect(await eventually { gate.asked == ["one", "one"] })
        // Then the folders are replaced, before anything has been published.
        stub.setResult(newer)
        let replace = Task { await catalog.setFolders([folderB]) }
        #expect(await eventually { gate.asked == ["one", "one", "two"] })

        // The scans of the old folder finish first. Neither is published: the direct caller
        // gets what its own scan found, and the subscriber gets nothing yet.
        gate.answer(0)
        gate.answer(1)
        #expect(await listing.value == older)
        let updates = await subscribing.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates.values.isEmpty)

        gate.answer(2)
        await replace.value
        #expect(await eventually { updates.values == [newer] })
        #expect(await catalog.models() == newer)
    }

    @Test func modelsCalledDuringAScanGetsThePublishedList() async {
        let gate = ArchitectureGate()
        stub.setResult(older)
        let catalog = makeCatalog(isArchitectureSupported: gate.isSupported)

        // Two callers before any scan has finished: each starts one.
        let first = Task { await catalog.models() }
        #expect(await eventually { gate.asked == ["one"] })
        let second = Task { await catalog.models() }
        #expect(await eventually { gate.asked == ["one", "one"] })

        gate.answer(0, supported: false)
        gate.answer(1, supported: false)
        let unsupported = ModelScanner.applyingArchitectureSupport(to: older) { _ in false }
        #expect(await first.value == unsupported)
        #expect(await second.value == unsupported)
        // From here on the cached list is served.
        #expect(await catalog.models() == unsupported)
        #expect(stub.count == 2)
        #expect(gate.asked == ["one", "one"])
    }

    // MARK: - Lifetime

    @Test func releasingTheCatalogStopsWatchingAndEndsItsStreams() async {
        var catalog: ModelCatalog? = makeCatalog(quietPeriod: .seconds(30))
        let updates = Collector(await catalog!.updates())
        #expect(await eventually { updates.values.count == 1 })
        // A rescan is pending when the catalog goes away; it never runs.
        await catalog!.folderDidChange()
        #expect(watcher.stopCount == 0)

        catalog = nil

        #expect(await eventually { watcher.stopCount == 1 })
        #expect(await eventually { updates.isFinished })
        watcher.fire()
        #expect(stub.count == 1)
    }
}

/// The catalog with the real scanner and the real watcher, on a real directory.
@Suite final class ModelCatalogIntegrationTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    @Test func listsModelsWithItsDefaults() async throws {
        try fixture.addHubModel("mlx-community/Supported", files: Sample.mlxModel(modelType: "llama"))
        try fixture.addHubModel("mlx-community/Exotic", files: Sample.mlxModel(modelType: "exotic"))

        let everything = ModelCatalog(folders: [fixture.root])
        #expect(await everything.models().map(\.availability.isAvailable) == [true, true])

        let picky = ModelCatalog(folders: [fixture.root], isArchitectureSupported: { $0 == "llama" })
        let models = await picky.models()
        #expect(models.map(\.displayName) == ["mlx-community/Supported", "mlx-community/Exotic"])
        #expect(models.map(\.availability.isAvailable) == [true, false])
        #expect(await picky.folders() == [fixture.root])
    }

    @Test func aModelDownloadedWhileRunningAppears() async throws {
        let catalog = ModelCatalog(
            folders: [fixture.root],
            watcher: FSEventsFolderWatcher(latency: .milliseconds(50)),
            quietPeriod: .milliseconds(100),
            maximumDelay: .seconds(1)
        )
        let updates = Collector(await catalog.updates())
        #expect(await eventually { updates.values == [[]] })

        // An interrupted download first: the repository exists but has no snapshot.
        let repository = fixture.repository("mlx-community/Arrives-Later")
        let interrupted = try await changing { round in
            try fixture.write(Data("rev1".utf8), to: repository.appending(path: "refs/main"))
            try fixture.write(Data(), to: repository.appending(path: ".no-exist/\(round)"))
        } until: {
            updates.values.last?.first?.format == .incomplete
        }
        #expect(interrupted)

        // Then the snapshot completes, several levels down.
        try fixture.addHubModel("mlx-community/Arrives-Later", files: Sample.mlxModel(quantizationBits: 8))
        let completed = try await changing { round in
            try fixture.write(Data(), to: repository.appending(path: ".no-exist/later-\(round)"))
        } until: {
            updates.values.last?.first?.availability == .available
        }
        #expect(completed)

        let model = try #require(updates.values.last?.first)
        #expect(model.ref.repoID == "mlx-community/Arrives-Later")
        #expect(model.ref.revision == "rev1")
        #expect(model.quantizationBits == 8)
        #expect(await catalog.models() == [model])
    }
}
