import Foundation
import Testing

@testable import ModelCatalog

@Suite struct ModelFoldersTests {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    private func defaults(_ environment: [String: String]) -> [String] {
        ModelFolders.defaults(environment: environment, homeDirectory: home).map(\.path)
    }

    @Test func defaultsToTheHuggingFaceCacheInTheHomeDirectory() {
        #expect(defaults([:]) == ["/Users/someone/.cache/huggingface/hub"])
    }

    @Test func hubCacheVariableWinsOverHome() {
        #expect(defaults(["HF_HUB_CACHE": "/Volumes/Models/hub", "HF_HOME": "/elsewhere"]) == ["/Volumes/Models/hub"])
    }

    @Test func homeVariableGetsHubAppended() {
        #expect(defaults(["HF_HOME": "/Volumes/hf"]) == ["/Volumes/hf/hub"])
        #expect(defaults(["HF_HOME": "/Volumes/hf/"]) == ["/Volumes/hf/hub"])
    }

    @Test func emptyValuesCountAsUnset() {
        #expect(defaults(["HF_HUB_CACHE": "", "HF_HOME": "/Volumes/hf"]) == ["/Volumes/hf/hub"])
        #expect(defaults(["HF_HUB_CACHE": "", "HF_HOME": ""]) == ["/Users/someone/.cache/huggingface/hub"])
    }

    @Test func tildeExpandsAgainstTheGivenHomeDirectory() {
        #expect(defaults(["HF_HUB_CACHE": "~/models/hub"]) == ["/Users/someone/models/hub"])
        #expect(defaults(["HF_HUB_CACHE": "~"]) == ["/Users/someone"])
        #expect(defaults(["HF_HOME": "~/hf"]) == ["/Users/someone/hf/hub"])
    }

    @Test func relativeValuesAreIgnored() {
        #expect(defaults(["HF_HUB_CACHE": "models/hub", "HF_HOME": "/Volumes/hf"]) == ["/Volumes/hf/hub"])
        #expect(defaults(["HF_HUB_CACHE": "~other/hub"]) == ["/Users/someone/.cache/huggingface/hub"])
    }

    @Test func pathsAreStandardized() {
        #expect(defaults(["HF_HUB_CACHE": "/Volumes/a/../Models//hub/"]) == ["/Volumes/Models/hub"])
    }

    @Test func defaultsReadTheProcessEnvironmentWhenNotGivenOne() {
        let folders = ModelFolders.defaults()
        #expect(folders.count == 1)
        #expect(folders[0].path.hasPrefix("/"))
        #expect(folders[0].isFileURL)
    }

    @Test func uniqueKeepsOrderAndDropsRepeats() {
        let first = URL(fileURLWithPath: "/models/a")
        let second = URL(fileURLWithPath: "/models/b", isDirectory: true)
        let folders = ModelFolders.unique([first, second, URL(fileURLWithPath: "/models/x/../a/"), second])
        #expect(folders.map(\.path) == ["/models/a", "/models/b"])
        #expect(folders.allSatisfy { $0.hasDirectoryPath })
    }

    @Test func uniqueTreatsALinkToAFolderAsThatFolder() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let real = try fixture.folder("real")
        let alias = fixture.root.appending(path: "alias")
        try fixture.link(alias, to: real.path)
        #expect(ModelFolders.unique([real, alias]).map(\.path) == [real.path])
        #expect(ModelFolders.unique([alias, real]).map(\.path) == [alias.path])
    }
}
