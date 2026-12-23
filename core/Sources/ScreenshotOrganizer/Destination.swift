import Foundation

/// Where an organized screenshot goes: `<destination>/<Category>/<Name>.<extension>`.
public enum Destination {
    /// The category a screenshot the model was not sure of is moved to.
    public static let needsReview = "Needs Review"
    /// The most existing categories the model is told of.
    static let maxCategoriesInPrompt = 60

    /// The category folders the destination has: its folders, without hidden ones and
    /// without "Needs Review", sorted. Empty when the destination is not there yet.
    static func categories(in destination: String, fileSystem: FileSystem) -> [String] {
        let names = (try? fileSystem.children(destination)) ?? []
        let folders = names.filter { name in
            !name.hasPrefix(".") && name != needsReview && fileSystem.status(destination + "/" + name)?.kind == .folder
        }
        return Array(
            folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(maxCategoriesInPrompt)
        )
    }

    /// The existing category that is the one wanted, whatever its letter case, accents or
    /// width, so that "maps and routes" goes into "Maps and Routes" and no second folder
    /// is made beside it. The wanted name itself when none is.
    static func matching(_ wanted: String, among existing: [String]) -> String {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return existing.first { $0.compare(wanted, options: options) == .orderedSame } ?? wanted
    }

    /// The `attempt`-th name tried in a folder: "Name.png", then "Name 2.png", "Name 3.png".
    static func path(folder: String, base: String, fileExtension: String, attempt: Int) -> String {
        let name = attempt == 1 ? base : "\(base) \(attempt)"
        return folder + "/" + (fileExtension.isEmpty ? name : name + "." + fileExtension)
    }
}
