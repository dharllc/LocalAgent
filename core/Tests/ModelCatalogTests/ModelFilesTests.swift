import Foundation
import Testing

@testable import ModelCatalog

@Suite final class ModelFilesTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    // MARK: - Disk

    @Test func statusFollowsLinksAndReportsMissingTargets() throws {
        let file = fixture.root.appending(path: "file")
        try fixture.write(Data(count: 42), to: file)
        try fixture.link(fixture.root.appending(path: "first"), to: "second")
        try fixture.link(fixture.root.appending(path: "second"), to: "file")
        try fixture.link(fixture.root.appending(path: "dangling"), to: "gone")

        let direct = try #require(Disk.status(file))
        let linked = try #require(Disk.status(fixture.root.appending(path: "first")))
        #expect(direct.size == 42)
        #expect(!direct.isDirectory)
        #expect(linked == direct)
        #expect(abs(direct.modified - Date().timeIntervalSince1970) < 60)
        #expect(Disk.status(fixture.root)?.isDirectory == true)
        #expect(Disk.status(fixture.root)?.identity != direct.identity)
        #expect(Disk.status(fixture.root.appending(path: "dangling")) == nil)
        #expect(Disk.status(fixture.root.appending(path: "absent")) == nil)
        #expect(Disk.isDirectory(fixture.root))
        #expect(!Disk.isDirectory(file))
        #expect(!Disk.isDirectory(fixture.root.appending(path: "absent")))
    }

    @Test func childrenAreSortedAndIncludeHiddenEntries() throws {
        for name in ["b", ".hidden", "a", "C"] {
            try fixture.write(Data(), to: fixture.root.appending(path: name))
        }
        #expect(Disk.children(of: fixture.root).map(\.lastPathComponent) == [".hidden", "C", "a", "b"])
        #expect(Disk.children(of: fixture.root.appending(path: "absent")).isEmpty)
        #expect(Disk.children(of: fixture.root.appending(path: "a")).isEmpty)
    }

    @Test func dataRefusesDirectoriesMissingFilesAndOversizedFiles() throws {
        let file = fixture.root.appending(path: "file")
        try fixture.write(Data(count: 100), to: file)
        #expect(Disk.data(at: file)?.count == 100)
        #expect(Disk.data(at: file, maximumBytes: 100)?.count == 100)
        #expect(Disk.data(at: file, maximumBytes: 99) == nil)
        #expect(Disk.data(at: fixture.root) == nil)
        #expect(Disk.data(at: fixture.root.appending(path: "absent")) == nil)
    }

    // MARK: - Metadata files

    @Test func decodeReturnsNilRatherThanThrowing() throws {
        let file = fixture.root.appending(path: "config.json")
        #expect(ModelFiles.decode(ConfigFile.self, at: file) == nil)

        try fixture.write(Sample.config(modelType: "llama", quantizationBits: 8, contextLength: 1024), to: file)
        let config = try #require(ModelFiles.decode(ConfigFile.self, at: file))
        #expect(config.modelType == "llama")
        #expect(config.hasQuantization)
        #expect(config.quantizationBits == 8)
        #expect(config.contextLength == 1024)

        // A file too large to be a metadata file is not read.
        #expect(ModelFiles.decode(ConfigFile.self, at: file, maximumBytes: 10) == nil)

        try fixture.write(Data("{".utf8), to: file)
        #expect(ModelFiles.decode(ConfigFile.self, at: file) == nil)
    }

    /// A vision-language model states the language model's context under `text_config`.
    @Test func contextLengthIsReadFromTheTextConfigWhenTheConfigHasNoneOfItsOwn() throws {
        let file = fixture.root.appending(path: "config.json")
        try fixture.write(
            Data(#"{"model_type": "qwen4_exp", "text_config": {"max_position_embeddings": 262144}}"#.utf8),
            to: file
        )
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == 262144)

        // The config's own value wins, and a text config that is not an object is ignored.
        try fixture.write(
            Data(
                #"{"model_type": "x", "max_position_embeddings": 8192, "text_config": {"max_position_embeddings": 4096}}"#
                    .utf8
            ),
            to: file
        )
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == 8192)
        try fixture.write(Data(#"{"model_type": "x", "text_config": 7}"#.utf8), to: file)
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == nil)
    }

    /// A model without position embeddings (Inkling 2) states how long its input may be as
    /// `model_max_length`, under `text_config`.
    @Test func contextLengthIsReadFromTheTextConfigsMaximumLengthWhenThereAreNoPositionEmbeddings() throws {
        let file = fixture.root.appending(path: "config.json")
        try fixture.write(
            Data(#"{"model_type": "inkling2_loop", "text_config": {"model_max_length": 1048576}}"#.utf8),
            to: file
        )
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == 1_048_576)

        // Position embeddings, where a config has them, are what is read.
        try fixture.write(
            Data(#"{"text_config": {"model_max_length": 1048576, "max_position_embeddings": 4096}}"#.utf8),
            to: file
        )
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == 4096)
        try fixture.write(Data(#"{"text_config": {"model_max_length": 0}}"#.utf8), to: file)
        #expect(ModelFiles.decode(ConfigFile.self, at: file)?.contextLength == nil)
    }

    @Test func anEmptyConfigObjectDecodesToNothingKnown() throws {
        let config = try JSONDecoder().decode(ConfigFile.self, from: Data("{}".utf8))
        #expect(config.modelType == nil)
        #expect(!config.hasQuantization)
        #expect(config.quantizationBits == nil)
        #expect(config.contextLength == nil)
        #expect(try !JSONDecoder().decode(TokenizerConfigFile.self, from: Data("{}".utf8)).hasChatTemplate)
        #expect(try JSONDecoder().decode(GenerationConfigFile.self, from: Data("{}".utf8)).overrides.isEmpty)
    }

    // MARK: - Safetensors header

    @Test func readsTheFormatFromASafetensorsHeader() throws {
        let file = fixture.root.appending(path: "model.safetensors")
        for format in ["mlx", "pt"] {
            try fixture.write(Sample.safetensors(format: format, payload: 4096), to: file)
            #expect(SafetensorsHeader.format(of: file) == format)
        }
        try fixture.write(Sample.safetensors(format: nil), to: file)
        #expect(SafetensorsHeader.format(of: file) == nil)
    }

    @Test func readsTheHeaderThroughALink() throws {
        try fixture.write(Sample.safetensors(format: "mlx"), to: fixture.root.appending(path: "blob"))
        try fixture.link(fixture.root.appending(path: "model.safetensors"), to: "blob")
        #expect(SafetensorsHeader.format(of: fixture.root.appending(path: "model.safetensors")) == "mlx")
    }

    @Test func aHeaderLongerThanTheLimitIsNotRead() throws {
        let file = fixture.root.appending(path: "model.safetensors")
        let contents = Sample.safetensors(format: "mlx")
        try fixture.write(contents, to: file)
        let headerLength = contents.count - 8 - 100
        #expect(SafetensorsHeader.format(of: file, maximumBytes: headerLength) == "mlx")
        #expect(SafetensorsHeader.format(of: file, maximumBytes: headerLength - 1) == nil)
    }

    @Test func aMissingOrUnreadableWeightsFileHasNoFormat() throws {
        #expect(SafetensorsHeader.format(of: fixture.root.appending(path: "absent.safetensors")) == nil)
        #expect(SafetensorsHeader.format(of: fixture.root) == nil)
    }
}

@Suite struct HubCacheTests {
    @Test(arguments: [
        ("models--mlx-community--DeepSeek-Prover-V2-7B-8bit", "mlx-community/DeepSeek-Prover-V2-7B-8bit"),
        ("models--Qwen--Qwen3-1.7B-Base", "Qwen/Qwen3-1.7B-Base"),
        ("models--gpt2", "gpt2"),
        ("models--org--name--with--dashes", "org/name--with--dashes"),
        ("models--org--name-with-single-dashes", "org/name-with-single-dashes"),
    ])
    func decodesModelDirectoryNames(name: String, repoID: String) {
        #expect(HubCache.entry(named: name) == .model(repoID: repoID))
    }

    @Test(arguments: ["datasets--org--data", "spaces--org--demo", "models--", "models----name", "models--org--"])
    func ignoresOtherCacheEntries(name: String) {
        #expect(HubCache.entry(named: name) == .ignored)
    }

    @Test(arguments: ["my-model", "blobs", "models", "models-org-name", "Models--org--name", "model--x"])
    func everythingElseIsAPlainDirectory(name: String) {
        #expect(HubCache.entry(named: name) == .plain)
    }
}

@Suite struct RescanDebounceTests {
    private let start = ContinuousClock.now

    @Test func aSingleChangeWaitsForTheQuietPeriod() {
        var debounce = RescanDebounce(quietPeriod: .seconds(1), maximumDelay: .seconds(5))
        #expect(debounce.firstPendingChange == nil)
        #expect(debounce.recordChange(at: start) == .seconds(1))
        #expect(debounce.firstPendingChange == start)
    }

    @Test func eachFurtherChangeRestartsTheQuietPeriodUntilTheMaximumDelay() {
        var debounce = RescanDebounce(quietPeriod: .seconds(1), maximumDelay: .seconds(5))
        #expect(debounce.recordChange(at: start) == .seconds(1))
        #expect(debounce.recordChange(at: start + .milliseconds(500)) == .seconds(1))
        #expect(debounce.recordChange(at: start + .seconds(4)) == .seconds(1))
        // Less than a quiet period remains before the deadline.
        #expect(debounce.recordChange(at: start + .milliseconds(4400)) == .milliseconds(600))
        #expect(debounce.recordChange(at: start + .seconds(5)) == .zero)
        // Past the deadline: rescan now.
        #expect(debounce.recordChange(at: start + .seconds(9)) == .zero)
        #expect(debounce.firstPendingChange == start)
    }

    @Test func resetStartsOver() {
        var debounce = RescanDebounce(quietPeriod: .seconds(1), maximumDelay: .seconds(5))
        _ = debounce.recordChange(at: start)
        _ = debounce.recordChange(at: start + .seconds(4))
        debounce.reset()
        #expect(debounce.firstPendingChange == nil)
        #expect(debounce.recordChange(at: start + .milliseconds(4900)) == .seconds(1))
        #expect(debounce.firstPendingChange == start + .milliseconds(4900))
    }

    @Test func aMaximumDelayShorterThanTheQuietPeriodWins() {
        var debounce = RescanDebounce(quietPeriod: .seconds(10), maximumDelay: .seconds(2))
        #expect(debounce.recordChange(at: start) == .seconds(2))
    }
}
