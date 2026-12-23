import Foundation
import Testing

@testable import AppCore

/// What a new image that starts from a picture is made of. See
/// docs/spec/image-generation.md, "Changing a picture".
@Suite struct ImageGenerationRequestTests {
    @Test func aRequestStartsFromNoPictureUnlessGivenOne() {
        #expect(ImageGenerationRequest(prompt: "a kite", shape: .square, seed: 1).references.isEmpty)
        let photo = Data([1, 2, 3])
        let edit = ImageGenerationRequest(prompt: "gray hair", width: 768, height: 1024, seed: 1, references: [photo])
        #expect(edit.references == [photo])
        #expect(edit.steps == nil)
    }

    /// A picture is read at its own proportions, at no more than a megapixel and never
    /// scaled up, each side cut down to a multiple of 16: as mflux reads a reference.
    @Test(arguments: [
        // Within a megapixel: only cut down to multiples of 16.
        (1024, 1024, 1024, 1024), (800, 600, 800, 592), (1000, 750, 992, 736), (17, 31, 16, 16),
        // Larger: scaled to a megapixel first, rounded half to even, then cut down.
        (2048, 2048, 1024, 1024), (2048, 1536, 1168, 880), (4032, 3024, 1168, 880), (1536, 2048, 880, 1168),
        (2048, 1365, 1248, 832), (3000, 1000, 1760, 576),
    ])
    func aPictureIsReadAtItsOwnProportions(width: Int, height: Int, readWidth: Int, readHeight: Int) throws {
        let size = try #require(ImageGenerationRequest.referenceSize(width: width, height: height))
        #expect(size.width == readWidth)
        #expect(size.height == readHeight)
        #expect(size.width * size.height <= ImageGenerationRequest.maximumReferencePixels)
    }

    /// Before its sides are cut, a picture is scaled to at most a megapixel, its sides
    /// rounded half to even; one that has no more is left at its own size.
    @Test(arguments: [
        (1030, 1020, 1029, 1019), (1025, 1024, 1024, 1024), (4032, 3024, 1182, 887), (3024, 4032, 887, 1182),
        (1920, 1080, 1365, 768), (3000, 1000, 1774, 591), (1024, 1024, 1024, 1024), (53, 71, 53, 71),
        (17, 61681, 17, 61681),
    ])
    func aPictureIsScaledToAMegapixel(width: Int, height: Int, scaledWidth: Int, scaledHeight: Int) {
        let scaled = ImageGenerationRequest.referenceScaledSize(width: width, height: height)
        #expect(scaled.width == scaledWidth)
        #expect(scaled.height == scaledHeight)
    }

    @Test func aPictureTooSmallToReadHasNoSize() {
        #expect(ImageGenerationRequest.referenceSize(width: 15, height: 400) == nil)
        #expect(ImageGenerationRequest.referenceSize(width: 400, height: 8) == nil)
        #expect(ImageGenerationRequest.referenceSize(width: 0, height: 400) == nil)
        #expect(ImageGenerationRequest.referenceSize(width: 400, height: -1) == nil)
        // A very long, thin picture loses its short side to the scaling.
        #expect(ImageGenerationRequest.referenceSize(width: 100_000, height: 16) == nil)
    }

    @Test func onlyAnImageModelOfAnEditingPipelineEditsImages() {
        func model(_ format: ModelFormat, _ type: String?) -> ModelDescriptor {
            ModelDescriptor(
                ref: ModelRef(sourceFolder: "/m", repoID: "org/m", revision: ""),
                directory: nil,
                format: format,
                availability: .available,
                modelType: type
            )
        }
        #expect(model(.imageGeneration, "Flux2KleinPipeline").editsImages)
        #expect(!model(.imageGeneration, "ZImagePipeline").editsImages)
        #expect(!model(.imageGeneration, nil).editsImages)
        #expect(!model(.mlx, "Flux2KleinPipeline").editsImages)
    }
}
