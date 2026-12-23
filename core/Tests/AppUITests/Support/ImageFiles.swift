import AppCore
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

@_exported import ImageTestSupport

@testable import AppUI

extension ScratchFiles {
    /// Writes a picture as a file of `type`.
    @discardableResult
    func writeImage(
        _ name: String,
        _ type: UTType = .png,
        width: Int = 40,
        height: Int = 20,
        fill: TestImage.Fill = .quarters,
        properties: [CFString: Any] = [:]
    ) throws -> URL {
        try write(name, data: TestImage.file(type, width: width, height: height, fill: fill, properties: properties))
    }
}

extension ImageNormalizer.Stored {
    /// Width and height, for comparing in one go.
    var size: [Int] { [width, height] }
}

extension CGImage {
    var size: [Int] { [width, height] }
}
