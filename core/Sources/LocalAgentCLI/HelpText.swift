import Foundation
import ScreenshotOrganizer

/// What `--help` prints. The defaults are written from the values the code uses, so the
/// two cannot drift apart.
enum HelpText {
    static let general = """
        localagent: LocalAgent from the command line

        USAGE
          localagent <command> [options]

        COMMANDS
          organize-screenshot   Classify, rename and file screenshots with a local vision model
          models                List the installed models, and which of them take images
          help [command]        Show this help, or a command's

        OPTIONS
          -h, --help            Show help
          --version             Show the app's version

        Everything runs on this Mac. Models are loaded with MLX in this process, and nothing is
        sent over a network.
        """

    static let models = """
        localagent models: list the installed models

        USAGE
          localagent models

        Lists every model found in the app's model folders (the Hugging Face cache by default,
        or the folders chosen in Settings > Models), and says of each whether it takes images.
        A model that takes images can classify screenshots.
        """

    static let organizeScreenshot = """
        localagent organize-screenshot: classify, rename and file screenshots

        Each screenshot is shown to a local vision model, which answers with a category, a short
        descriptive name and its confidence. The file is then moved to
          <destination>/<Category>/<Descriptive Name>.<extension>
        Nothing is ever overwritten: a name that is taken gets a number ("Name 2.png"). On any
        failure the original stays where it is.

        USAGE
          localagent organize-screenshot --file <image> [--file <image> ...] [options]
          localagent organize-screenshot --watch [<folder>] [options]
          localagent organize-screenshot --new [<folder>] [options]
          localagent organize-screenshot --existing [<folder>] [options]
          localagent organize-screenshot --enable [options]
          localagent organize-screenshot --disable | --status | --runs

        ACTIONS
          --file <image>         Organize this image now. May be given more than once. Any image
                                 is taken, whatever its name.
          --watch [<folder>]     Watch a folder until stopped (Control-C), and organize each
                                 screenshot as it is saved there. Screenshots that were there
                                 before the folder was first watched are left alone.
          --new [<folder>]       Organize the screenshots saved since the last run, once.
                                 This is what a schedule runs.
          --existing [<folder>]  Organize every screenshot already in a folder, once.
          --enable               Save the options given and run by itself from now on, with a
                                 launch agent that starts at login: as each screenshot is
                                 saved, or on a schedule with --every. With --enable, --watch
                                 names the folder.
          --disable              Stop running by itself and remove the launch agent. The saved
                                 settings and runs are kept.
          --status               Show the saved settings and whether it is running.
          --runs                 Show the last runs and what became of each screenshot.

        OPTIONS                                                              DEFAULT
          --destination <folder>   Where the category folders are made     \(OrganizerSettings.defaultDestinationFolder)
          --model <repository>     An installed model that takes images    the only one installed
          --min-confidence <0-1>   Below this, a screenshot is uncertain   \(OrganizerSettings.defaultMinimumConfidence)
          --uncertain <review|leave>
                                   An uncertain screenshot is moved to     review
                                   "Needs Review", or left where it is
          --any-name               Take every image in the folder, not     off
                                   only likely macOS screenshots
          --screenshots-only       Take only likely macOS screenshots
                                   again, where --any-name was saved
          --instructions <text>    Your own instructions to the model,     none
                                   added to its prompt
          --every <minutes>        With --enable: run on a schedule        as each is saved
          --on-save                With --enable: run as each screenshot
                                   is saved
          --dry-run                Classify and print where each file would go. Nothing is
                                   moved, made or saved.
          --data-folder <folder>   The app's data folder                   ~/\(OrganizerPaths.defaultDataFolder)
          --home <folder>          What ~ stands for, when it is not your  your home folder
                                   home folder. The app's tests give it.
                                   Not with --enable or --disable.
          --started-by <manual|watch|schedule|app>
                                   What started the run, for its record. The launch agent
                                   and the app give it; a person need not.
          -h, --help               Show this help

        The watched folder is \(OrganizerSettings.defaultWatchedFolder) unless one is given or saved. Options that are not given
        take the saved settings (see --status), then the defaults above.

        WHAT IS A SCREENSHOT
          An image file (\(ScreenshotFilter.imageExtensions.sorted().joined(separator: ", ")))
          directly in the watched folder that macOS marked as a screen capture, or whose name
          begins "Screenshot" or "Screen Shot". Hidden and temporary files, folders, and
          everything inside the destination are left alone.

        PRIVACY
          Screenshots are read and classified on this Mac. Nothing is sent over a network. What
          became of each screenshot is saved as a run in the app's data folder, and shown in the
          app under Window > Tasks. Nothing else is written: there is no log.

        EXIT STATUS
          0 when everything asked for was done, 1 when a screenshot failed or a run could not
          start, 2 when the command was not understood.
        """
}
