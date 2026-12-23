import ScreenshotOrganizer
import Testing

@testable import LocalAgentCLI

@Suite("What --help prints")
struct HelpTextTests {
    @Test("The tool's help names every command and the options of the tool itself")
    func general() {
        let help = HelpText.general
        #expect(help.hasPrefix("localagent: LocalAgent from the command line"))
        #expect(help.contains("localagent <command> [options]"))
        for command in ["organize-screenshot", "models", "help [command]"] {
            #expect(help.contains("\n  \(command) "), "\(command) is not listed")
        }
        #expect(help.contains("-h, --help"))
        #expect(help.contains("--version"))
        #expect(help.contains("nothing is\nsent over a network"))
    }

    @Test("The models command's help says what it lists and where it looks")
    func models() {
        let help = HelpText.models
        #expect(help.hasPrefix("localagent models: list the installed models"))
        #expect(help.contains("  localagent models\n"))
        #expect(help.contains("Hugging Face cache"))
        #expect(help.contains("takes images"))
    }

    @Test("The organizer's help names every option the command takes")
    func everyOption() {
        let help = HelpText.organizeScreenshot
        #expect(help.hasPrefix("localagent organize-screenshot: classify, rename and file screenshots"))
        for option in OrganizeRequest.options {
            #expect(help.contains("--\(option.name)"), "--\(option.name) is not in the help")
        }
        #expect(help.contains("-h, --help"))
        // Every action has a line of its own under ACTIONS.
        for action in OrganizeRequest.actions {
            #expect(help.contains("\n  --\(action) "), "--\(action) is not listed as an action")
        }
    }

    @Test("The organizer's help gives the defaults, from the values the code uses")
    func defaults() {
        let help = HelpText.organizeScreenshot
        #expect(help.contains("Where the category folders are made     ~/Desktop/Screenshots\n"))
        #expect(help.contains("An installed model that takes images    the only one installed\n"))
        #expect(help.contains("Below this, a screenshot is uncertain   0.6\n"))
        #expect(help.contains("An uncertain screenshot is moved to     review\n"))
        #expect(help.contains("Take every image in the folder, not     off\n"))
        #expect(help.contains("Your own instructions to the model,     none\n"))
        #expect(help.contains("With --enable: run on a schedule        as each is saved\n"))
        #expect(
            help.contains("The app's data folder                   ~/Library/Application Support/LocalAgent Electron\n")
        )
        #expect(help.contains("The watched folder is ~/Desktop unless one is given or saved."))

        #expect(help.contains(OrganizerSettings.defaultDestinationFolder))
        #expect(help.contains("\(OrganizerSettings.defaultMinimumConfidence)"))
        #expect(help.contains("~/" + OrganizerPaths.defaultDataFolder))
    }

    @Test("The organizer's help says what a screenshot is, what is kept, and what the statuses mean")
    func rest() {
        let help = HelpText.organizeScreenshot
        let kinds = ScreenshotFilter.imageExtensions.sorted().joined(separator: ", ")
        #expect(help.contains("An image file (\(kinds))\n"))
        #expect(kinds.contains("png"))
        #expect(help.contains("<destination>/<Category>/<Descriptive Name>.<extension>"))
        #expect(help.contains("Nothing is ever overwritten"))
        #expect(help.contains("On any\nfailure the original stays where it is."))
        #expect(help.contains("\"Needs Review\""))
        #expect(help.contains("Nothing is sent over a network."))
        #expect(help.contains("there is no log"))
        #expect(help.contains("0 when everything asked for was done, 1 when a screenshot failed or a run could not\n"))
        #expect(help.contains("2 when the command was not understood."))
    }
}
