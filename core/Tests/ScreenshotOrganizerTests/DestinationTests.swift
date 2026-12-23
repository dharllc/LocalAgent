import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Where an organized screenshot goes")
struct DestinationTests {
    let scratch = Scratch()

    @Test("The existing categories are the destination's folders, without hidden ones and without Needs Review")
    func categories() {
        for folder in ["Receipts", "maps and routes", "Chats 10", "Chats 2", ".hidden", "Needs Review"] {
            scratch.folder("Screenshots/" + folder)
        }
        scratch.file("Screenshots/Loose File.png")

        let categories = Destination.categories(in: scratch.path + "/Screenshots", fileSystem: .system)
        #expect(categories == ["Chats 2", "Chats 10", "maps and routes", "Receipts"])
    }

    @Test("A destination that is not there yet has no categories")
    func noDestination() {
        #expect(Destination.categories(in: scratch.path + "/Screenshots", fileSystem: .system).isEmpty)
    }

    @Test("No more categories are named to the model than the limit")
    func limit() {
        for number in 1...(Destination.maxCategoriesInPrompt + 5) {
            scratch.folder("Screenshots/Category \(number)")
        }
        let categories = Destination.categories(in: scratch.path + "/Screenshots", fileSystem: .system)
        #expect(categories.count == Destination.maxCategoriesInPrompt)
        #expect(categories.first == "Category 1")
    }

    @Test("A category that exists under another letter case, accent or width is the one used")
    func matching() {
        let existing = ["Maps and Routes", "Café Menus", "Receipts"]
        #expect(Destination.matching("maps and routes", among: existing) == "Maps and Routes")
        #expect(Destination.matching("MAPS AND ROUTES", among: existing) == "Maps and Routes")
        #expect(Destination.matching("Cafe Menus", among: existing) == "Café Menus")
        #expect(Destination.matching("Ｒｅｃｅｉｐｔｓ", among: existing) == "Receipts")
        #expect(Destination.matching("Maps", among: existing) == "Maps")
        #expect(Destination.matching("Travel", among: []) == "Travel")
    }

    @Test("The first name tried is the name itself, and the next ones carry a number")
    func path() {
        #expect(
            Destination.path(folder: "/d/Maps", base: "Route", fileExtension: "png", attempt: 1) == "/d/Maps/Route.png"
        )
        #expect(
            Destination.path(folder: "/d/Maps", base: "Route", fileExtension: "png", attempt: 2)
                == "/d/Maps/Route 2.png"
        )
        #expect(Destination.path(folder: "/d/Maps", base: "Route", fileExtension: "", attempt: 3) == "/d/Maps/Route 3")
        #expect(Destination.needsReview == "Needs Review")
    }
}
