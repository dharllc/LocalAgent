import AppCore
import Foundation
import Testing

@Suite struct ModelFormatTests {
    @Test(arguments: [
        (ModelFormat.mlx, "mlx"),
        (.safetensors, "safetensors"),
        (.gguf, "gguf"),
        (.incomplete, "incomplete"),
        (.unsupported, "unsupported"),
    ])
    func rawValue(format: ModelFormat, raw: String) {
        #expect(format.rawValue == raw)
        #expect(ModelFormat(rawValue: raw) == format)
    }

    @Test func allCasesListsEveryClassification() {
        #expect(
            ModelFormat.allCases == [
                .mlx, .safetensors, .gguf, .imageGeneration, .videoGeneration, .incomplete, .unsupported,
            ]
        )
        #expect(ModelFormat.imageGeneration.rawValue == "image_generation")
        #expect(ModelFormat.videoGeneration.rawValue == "video_generation")
    }

    @Test func unknownRawValueIsRejected() {
        #expect(ModelFormat(rawValue: "GGUF") == nil)
        #expect(throws: DecodingError.self) { try decode([ModelFormat].self, from: #"["onnx"]"#) }
    }

    @Test func codableUsesTheRawValue() throws {
        #expect(try decode([ModelFormat].self, from: #"["mlx","gguf"]"#) == [.mlx, .gguf])
        #expect(try roundTrip(ModelFormat.allCases) == ModelFormat.allCases)
    }
}

@Suite struct ModelAvailabilityTests {
    let reason = "GGUF models are not supported."

    @Test func availableIsAvailableAndHasNoReason() {
        let availability = ModelAvailability.available
        #expect(availability.isAvailable)
        #expect(availability.unavailableReason == nil)
    }

    @Test func unavailableIsNotAvailableAndKeepsItsReasonVerbatim() {
        let availability = ModelAvailability.unavailable(reason: reason)
        #expect(!availability.isAvailable)
        #expect(availability.unavailableReason == reason)
    }

    @Test func unavailableWithAnEmptyReasonIsStillUnavailable() {
        let availability = ModelAvailability.unavailable(reason: "")
        #expect(!availability.isAvailable)
        #expect(availability.unavailableReason == "")
    }

    @Test func equalityComparesTheReason() {
        #expect(ModelAvailability.unavailable(reason: reason) == .unavailable(reason: reason))
        #expect(ModelAvailability.unavailable(reason: reason) != .unavailable(reason: "Still downloading."))
        #expect(ModelAvailability.unavailable(reason: reason) != .available)
        let distinct: Set<ModelAvailability> = [
            .available, .available, .unavailable(reason: reason), .unavailable(reason: reason),
        ]
        #expect(distinct.count == 2)
    }

    @Test func codableRoundTripPreservesTheCaseAndReason() throws {
        let values: [ModelAvailability] = [.available, .unavailable(reason: reason)]
        #expect(try roundTrip(values) == values)
    }
}

@Suite struct ModelDescriptorTests {
    /// Every field set to a non-default value.
    let full = ModelDescriptor(
        ref: Fixture.ref,
        directory: URL(fileURLWithPath: "/Users/test/.cache/huggingface/hub/models--x/snapshots/rev-a"),
        format: .mlx,
        availability: .available,
        quantizationBits: 8,
        sizeOnDisk: 7_500_000_000,
        hasChatTemplate: true,
        supportsTools: true,
        contextLength: 32_768,
        modelType: "qwen2",
        generationDefaults: Fixture.overrides
    )

    /// Only the required arguments, the way the catalog reports a folder with no snapshot.
    let minimal = ModelDescriptor(
        ref: ModelRef(sourceFolder: Fixture.sourceFolder, repoID: "unsloth/Inkling-2-Mini-GGUF", revision: ""),
        directory: nil,
        format: .incomplete,
        availability: .unavailable(reason: "The download is incomplete.")
    )

    @Test func initStoresEveryField() {
        #expect(full.ref == Fixture.ref)
        #expect(full.directory?.path == "/Users/test/.cache/huggingface/hub/models--x/snapshots/rev-a")
        #expect(full.format == .mlx)
        #expect(full.availability == .available)
        #expect(full.quantizationBits == 8)
        #expect(full.sizeOnDisk == 7_500_000_000)
        #expect(full.hasChatTemplate)
        #expect(full.supportsTools)
        #expect(full.contextLength == 32_768)
        #expect(full.modelType == "qwen2")
        #expect(full.generationDefaults == Fixture.overrides)
    }

    /// The defaults describe a model nothing is known about: no size, no chat template, no
    /// settings of its own. In particular `hasChatTemplate` must not default to true, or a
    /// base model would be offered for chat. Nor must `supportsTools`, or a model that was
    /// never told about its tools would be offered for a tool session.
    @Test func defaultsDescribeAModelNothingIsKnownAbout() {
        #expect(minimal.directory == nil)
        #expect(minimal.quantizationBits == nil)
        #expect(minimal.sizeOnDisk == 0)
        #expect(!minimal.hasChatTemplate)
        #expect(!minimal.supportsTools)
        #expect(minimal.contextLength == nil)
        #expect(minimal.modelType == nil)
        #expect(minimal.generationDefaults.isEmpty)
    }

    @Test func idIsTheModelRef() {
        #expect(full.id == Fixture.ref)
        #expect(minimal.id == minimal.ref)
    }

    /// Two revisions of one repository are separate picker entries.
    @Test func revisionsOfOneRepositoryHaveDifferentIDs() {
        var other = full
        other.ref.revision = "rev-b"
        #expect(other.id != full.id)
        #expect(other.ref.settingsKey == full.ref.settingsKey)
    }

    @Test func displayNameIsTheFullRepositoryID() {
        #expect(full.displayName == "mlx-community/DeepSeek-Prover-V2-7B-8bit")
        #expect(minimal.displayName == "unsloth/Inkling-2-Mini-GGUF")
    }

    @Test(arguments: [(4, "4bit"), (8, "8bit"), (16, "16bit")])
    func quantizationLabelIsBitsFollowedByBit(bits: Int, label: String) {
        var descriptor = full
        descriptor.quantizationBits = bits
        #expect(descriptor.quantizationLabel == label)
    }

    @Test func quantizationLabelIsNilWhenBitsAreUnknown() {
        #expect(minimal.quantizationLabel == nil)
    }

    @Test func equalityComparesEveryField() {
        var changed = full
        changed.sizeOnDisk += 1
        #expect(changed != full)
        #expect(Set([full, full, changed, minimal]).count == 3)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        #expect(try roundTrip(full) == full)
        #expect(try roundTrip(minimal) == minimal)
    }
}
