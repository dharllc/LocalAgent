import AppCore
import Foundation
import Testing

/// docs/spec/models.md, "Model identity": a new revision of the same repository is the same
/// model for settings and a distinguishable one for analytics.
@Suite struct ModelRefTests {
    let revisionA = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "rev-a")
    let revisionB = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "rev-b")

    @Test func initStoresEveryField() {
        #expect(revisionA.sourceFolder == Fixture.sourceFolder)
        #expect(revisionA.repoID == Fixture.repoID)
        #expect(revisionA.revision == "rev-a")
    }

    // MARK: settingsKey

    @Test func settingsKeyIsTheSameAcrossRevisions() {
        #expect(revisionA != revisionB)
        #expect(revisionA.settingsKey == revisionB.settingsKey)
    }

    @Test func settingsKeyIsSourceFolderThenRepository() {
        #expect(revisionA.settingsKey == "/Users/test/.cache/huggingface/hub|mlx-community/DeepSeek-Prover-V2-7B-8bit")
    }

    @Test func settingsKeyDiffersBetweenSourceFolders() {
        let elsewhere = ModelRef(sourceFolder: "/Volumes/Models", repoID: Fixture.repoID, revision: "rev-a")
        #expect(elsewhere.settingsKey != revisionA.settingsKey)
    }

    @Test func settingsKeyDiffersBetweenRepositories() {
        let other = ModelRef(
            sourceFolder: Fixture.sourceFolder,
            repoID: "unsloth/Inkling-2-Mini-GGUF",
            revision: "rev-a"
        )
        #expect(other.settingsKey != revisionA.settingsKey)
    }

    @Test func settingsKeyIgnoresAnEmptyRevision() {
        let noSnapshot = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "")
        #expect(noSnapshot.settingsKey == revisionA.settingsKey)
    }

    // MARK: analyticsKey

    @Test func analyticsKeyDiffersAcrossRevisions() {
        #expect(revisionA.analyticsKey != revisionB.analyticsKey)
    }

    @Test func analyticsKeyIsRepositoryAtRevision() {
        #expect(revisionA.analyticsKey == "mlx-community/DeepSeek-Prover-V2-7B-8bit@rev-a")
        #expect(revisionB.analyticsKey == "mlx-community/DeepSeek-Prover-V2-7B-8bit@rev-b")
    }

    @Test func analyticsKeyWithAnEmptyRevisionIsJustTheRepository() {
        let noSnapshot = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "")
        #expect(noSnapshot.analyticsKey == "mlx-community/DeepSeek-Prover-V2-7B-8bit")
        #expect(!noSnapshot.analyticsKey.contains("@"))
    }

    /// The analytics key is what `generations.model_ref` stores. It names the repository and
    /// revision only, so a path under the user's home directory never reaches the metrics table.
    @Test func analyticsKeyLeavesOutTheSourceFolder() {
        let elsewhere = ModelRef(sourceFolder: "/Volumes/Models", repoID: Fixture.repoID, revision: "rev-a")
        #expect(elsewhere.analyticsKey == revisionA.analyticsKey)
        #expect(!revisionA.analyticsKey.contains(Fixture.sourceFolder))
    }

    // MARK: shortName

    @Test func shortNameDropsTheOrganization() {
        #expect(revisionA.shortName == "DeepSeek-Prover-V2-7B-8bit")
    }

    @Test func shortNameWithoutAnOrganizationIsTheWholeRepositoryID() {
        let ref = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: "local-model", revision: "rev-a")
        #expect(ref.shortName == "local-model")
    }

    @Test func shortNameSplitsOnlyAtTheFirstSlash() {
        let ref = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: "org/family/model", revision: "rev-a")
        #expect(ref.shortName == "family/model")
    }

    @Test func shortNameOfAnEmptyRepositoryIDIsEmpty() {
        let ref = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: "", revision: "rev-a")
        #expect(ref.shortName.isEmpty)
    }

    // MARK: Identity and coding

    @Test func equalityAndHashingUseAllThreeFields() {
        let sameAsA = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "rev-a")
        let elsewhere = ModelRef(sourceFolder: "/Volumes/Models", repoID: Fixture.repoID, revision: "rev-a")
        let other = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: "local-model", revision: "rev-a")

        #expect(sameAsA == revisionA)
        #expect(sameAsA.hashValue == revisionA.hashValue)
        #expect(Set([revisionA, sameAsA, revisionB, elsewhere, other]).count == 4)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(revisionA) == revisionA)

        let noSnapshot = ModelRef(sourceFolder: Fixture.sourceFolder, repoID: Fixture.repoID, revision: "")
        #expect(try roundTrip(noSnapshot) == noSnapshot)
    }

    @Test func encodesUnderItsPropertyNames() throws {
        let object = try jsonObject(revisionA)
        #expect(Set(object.keys) == ["sourceFolder", "repoID", "revision"])
        #expect(object["sourceFolder"] as? String == Fixture.sourceFolder)
        #expect(object["repoID"] as? String == Fixture.repoID)
        #expect(object["revision"] as? String == "rev-a")
    }
}
