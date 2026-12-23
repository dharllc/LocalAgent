import Foundation
import Testing

@testable import AppCore

@Suite("Skills: names and the SKILL.md file")
struct SkillTests {
    // MARK: Names

    @Test(
        "A name is lowercase letters, digits and hyphens, 1 to 64 characters",
        arguments: ["a", "release-notes", "pdf2md", "playwright-cli", String(repeating: "a", count: 64)]
    )
    func validNames(name: String) {
        #expect(SkillName.problem(with: name) == nil)
    }

    @Test(
        "Anything else is refused, and the reason gives the rule",
        arguments: [
            "PDF", "-pdf", "pdf-", "pdf--md", "two words", "naïve", "a/b", "a.b", "..", "_x",
            String(repeating: "a", count: 65),
        ]
    )
    func invalidNames(name: String) throws {
        let problem = try #require(SkillName.problem(with: name))
        #expect(problem.hasPrefix("\"\(name)\" cannot be a skill's name."))
        #expect(problem.contains("lowercase letters, digits and hyphens"))
    }

    @Test("No name at all says so")
    func emptyName() throws {
        #expect(try #require(SkillName.problem(with: "")).hasPrefix("The skill has no name."))
    }

    // MARK: Reading

    @Test("The name, the description and the instructions are read")
    func plain() throws {
        let document = try SkillDocument(
            parsing: """
                ---
                name: release-notes
                description: Writes release notes from the commits since the last tag.
                ---

                # Release notes

                1. Run `git log`.

                """
        )
        #expect(document.name == "release-notes")
        #expect(document.description == "Writes release notes from the commits since the last tag.")
        #expect(document.instructions == "# Release notes\n\n1. Run `git log`.")
    }

    @Test("The Playwright CLI skill's own opening block is read, with the key the app passes over")
    func playwright() throws {
        let document = try SkillDocument(
            parsing: """
                ---
                name: playwright-cli
                description: Automate browser interactions, test web pages and work with Playwright tests.
                allowed-tools: Bash(playwright-cli:*) Bash(npx playwright:*) Bash(npx --no-install playwright:*)
                ---

                # Browser Automation with playwright-cli
                """
        )
        #expect(document.name == "playwright-cli")
        #expect(document.description == "Automate browser interactions, test web pages and work with Playwright tests.")
        #expect(document.instructions == "# Browser Automation with playwright-cli")
    }

    @Test("Quoted values, with their escapes")
    func quoted() throws {
        let double = try SkillDocument(
            parsing: "---\nname: \"quoted\"\ndescription: \"Says \\\"hi\\\": a\\\\b\\n2\\tx\\q\\\"\n---\n"
        )
        #expect(double.name == "quoted")
        #expect(double.description == "Says \"hi\": a\\b\n2\txq")
        let single = try SkillDocument(parsing: "---\nname: 'single'\ndescription: 'It''s here # not a comment'\n---\n")
        #expect(single.name == "single")
        #expect(single.description == "It's here # not a comment")
    }

    @Test("A value written as a block, folded or kept line by line")
    func blocks() throws {
        let folded = try SkillDocument(
            parsing: """
                ---
                name: folded
                description: >-
                  Writes the notes
                  for a release.

                  Use it before tagging.
                ---
                Body
                """
        )
        #expect(folded.description == "Writes the notes for a release.\nUse it before tagging.")
        let literal = try SkillDocument(
            parsing: "---\nname: literal\ndescription: |\n  One\n  Two\n\n---\nBody"
        )
        #expect(literal.description == "One\nTwo")
    }

    @Test("Plain text goes on over indented lines and ends at a comment")
    func continued() throws {
        let document = try SkillDocument(
            parsing: """
                ---
                # A comment, then a blank line.

                name: continued   # the name
                description: Writes the notes
                  for a release,
                  and tags it.
                metadata:
                  author: someone
                  description: not this one
                tags:
                  - a
                not a key
                ---
                Body
                """
        )
        #expect(document.name == "continued")
        #expect(document.description == "Writes the notes for a release, and tags it.")
    }

    @Test("Windows line endings and a byte-order mark are read through")
    func lineEndings() throws {
        let document = try SkillDocument(
            parsing: "\u{FEFF}---\r\nname: crlf\r\ndescription: Works.\r\n--- \r\nBody\r\nMore\r\n"
        )
        #expect(document.name == "crlf")
        #expect(document.description == "Works.")
        #expect(document.instructions == "Body\nMore")
    }

    @Test("A skill may have no instructions")
    func noInstructions() throws {
        #expect(try SkillDocument(parsing: "---\nname: bare\ndescription: Nothing more.\n---").instructions == "")
    }

    // MARK: What is wrong with a file

    @Test("A file that does not begin with the block says how it must begin")
    func noOpening() {
        for text in ["", "# Just Markdown", "name: x\ndescription: y"] {
            #expect(throws: SkillProblem.self) { try SkillDocument(parsing: text) }
        }
        #expect {
            try SkillDocument(parsing: "# Just Markdown")
        } throws: { error in
            (error as? SkillProblem)?.message.hasPrefix("SKILL.md must begin with a line of three hyphens") == true
        }
    }

    @Test("A block that is never closed says so")
    func notClosed() {
        #expect {
            try SkillDocument(parsing: "---\nname: open\ndescription: Never closed.\n")
        } throws: { error in
            (error as? SkillProblem)?.message.hasPrefix("The block at the top of SKILL.md is not closed.") == true
        }
    }

    @Test("A missing or impossible name, and a missing description")
    func missingFields() {
        #expect {
            try SkillDocument(parsing: "---\ndescription: No name.\n---\n")
        } throws: { error in
            (error as? SkillProblem)?.message.hasPrefix("The skill has no name.") == true
        }
        #expect {
            try SkillDocument(parsing: "---\nname: Not Valid\ndescription: A bad name.\n---\n")
        } throws: { error in
            (error as? SkillProblem)?.message.hasPrefix("\"Not Valid\" cannot be a skill's name.") == true
        }
        for text in [
            "---\nname: fine\n---\n", "---\nname: fine\ndescription:\n---\n",
            "---\nname: fine\ndescription: \"\"\n---\n",
        ] {
            #expect {
                try SkillDocument(parsing: text)
            } throws: { error in
                (error as? SkillProblem)?.message.hasPrefix("SKILL.md has no description.") == true
            }
        }
    }

    // MARK: Writing

    @Test("A skill written in the app reads back as it was written")
    func roundTrip() throws {
        let description = "Says \"hello\" \\ back,\n  on two lines:\tand more"
        let text = SkillDocument.text(
            name: "greeter",
            description: description,
            instructions: "\n\n# Greet\n\nSay hi.\n\n"
        )
        #expect(
            text == """
                ---
                name: greeter
                description: "Says \\"hello\\" \\\\ back, on two lines: and more"
                ---

                # Greet

                Say hi.

                """
        )
        let document = try SkillDocument(parsing: text)
        #expect(
            document
                == SkillDocument(
                    name: "greeter",
                    description: "Says \"hello\" \\ back, on two lines: and more",
                    instructions: "# Greet\n\nSay hi."
                )
        )
    }

    @Test("The template a new skill starts from is a skill")
    func template() throws {
        let document = try SkillDocument(parsing: SkillDocument.template)
        #expect(document.name == "my-skill")
        #expect(document.instructions.hasPrefix("# My skill"))
        #expect(SkillDocument.fileName == "SKILL.md")
    }

    // MARK: Entries, limits and errors

    @Test("An entry can be used when nothing is wrong with it")
    func entries() {
        var entry = SkillEntry(name: "notes", folderPath: "/skills/notes")
        #expect(entry.isUsable)
        #expect(entry.id == "notes")
        #expect(entry.text.isEmpty && entry.description.isEmpty && entry.instructions.isEmpty && entry.files.isEmpty)
        entry.problem = "This folder has no SKILL.md file."
        #expect(!entry.isUsable)
        let source = SkillSource(name: "notes", text: "---", files: ["a.md"], totalBytes: 12)
        #expect(source.files == ["a.md"] && source.totalBytes == 12)
    }

    @Test("The limits are the documented ones")
    func limits() {
        let limits = SkillLimits()
        #expect(limits.maxDocumentBytes == 256_000)
        #expect(limits.maxListedFiles == 200)
        #expect(limits.maxImportFiles == 500)
        #expect(limits.maxImportBytes == 20_000_000)
    }

    @Test("Every failure of the store has a sentence for the user")
    func storeErrors() {
        #expect(SkillStoreError.invalid("Not a skill.").message == "Not a skill.")
        #expect(SkillStoreError.nameTaken("notes").message == "There is already a skill named \"notes\".")
        #expect(
            SkillStoreError.changedMeanwhile("notes").message
                == "The skill \"notes\" was changed in the meantime, so nothing was written."
        )
        #expect(SkillStoreError.failed("The disk is full.").message == "The disk is full.")
        #expect(SkillProblem("x").message == "x")
    }
}
