import Foundation

/// What the highlighter needs to know about one language. Small on purpose: comments,
/// strings, numbers, keywords, and (for data and markup languages) property names.
struct SyntaxGrammar: Sendable {
    var keywords: Set<String> = []
    var caseInsensitiveKeywords = false
    var lineComments: [[UInt8]] = []
    /// The markers of a comment that can span lines. Empty when the language has none.
    var blockComment: (open: [UInt8], close: [UInt8]) = (open: [], close: [])
    var quotes: [UInt8] = [Ascii.doubleQuote, Ascii.singleQuote]
    /// Quote characters whose strings may run over several lines.
    var multilineQuotes: [UInt8] = []
    /// Whether three quotes in a row open a string that runs until the next three.
    var tripleQuotes = false
    /// Bytes allowed inside an identifier besides letters, digits, and the underscore.
    var identifierExtras: [UInt8] = []
    /// HTML and XML: tag names and attributes are highlighted; text between tags is not.
    var isMarkup = false
    /// Whether a name or string directly before a colon is a property name.
    var propertyBeforeColon = false

    /// The grammar for a fence's language label, or nil for a language that is not known
    /// (which is shown as plain text).
    static func named(_ language: String) -> SyntaxGrammar? {
        aliases[language].flatMap { grammars[$0] }
    }

    /// Every label that selects a grammar.
    static var knownLanguages: [String] { aliases.keys.sorted() }

    private static func words(_ list: String) -> Set<String> {
        Set(list.split(separator: " ").map(String.init))
    }

    private static let slashes = Array("//".utf8)
    private static let dashes = Array("--".utf8)
    private static let hash = [Ascii.hash]
    private static let cBlockComment = (open: Array("/*".utf8), close: Array("*/".utf8))

    private static let aliases: [String: String] = [
        "swift": "swift",
        "python": "python", "py": "python", "python3": "python",
        "javascript": "javascript", "js": "javascript", "jsx": "javascript", "mjs": "javascript",
        "typescript": "javascript", "ts": "javascript", "tsx": "javascript",
        "json": "json", "jsonc": "json", "json5": "json",
        "bash": "bash", "sh": "bash", "zsh": "bash", "shell": "bash", "console": "bash",
        "c": "c", "h": "c", "cpp": "c", "c++": "c", "cc": "c", "cxx": "c", "hpp": "c", "objc": "c",
        "rust": "rust", "rs": "rust",
        "go": "go", "golang": "go",
        "java": "java",
        "html": "html", "xml": "html", "svg": "html", "xhtml": "html",
        "css": "css", "scss": "css",
        "sql": "sql", "mysql": "sql", "postgresql": "sql", "postgres": "sql", "sqlite": "sql",
        "yaml": "yaml", "yml": "yaml",
        "lean": "lean", "lean4": "lean",
    ]

    private static let grammars: [String: SyntaxGrammar] = [
        "swift": SyntaxGrammar(
            keywords: words(
                """
                actor any as associatedtype async await break case catch class continue default defer deinit do \
                else enum extension fallthrough false fileprivate final for func guard if import in indirect init \
                inout internal is isolated lazy let mutating nil nonisolated nonmutating open operator override \
                private protocol public repeat rethrows return self Self some static struct subscript super switch \
                throw throws true try typealias unowned var weak where while
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment,
            quotes: [Ascii.doubleQuote],
            tripleQuotes: true
        ),
        "python": SyntaxGrammar(
            keywords: words(
                """
                and as assert async await break case class continue def del elif else except False finally for \
                from global if import in is lambda match None nonlocal not or pass raise return True try while \
                with yield
                """
            ),
            lineComments: [hash],
            tripleQuotes: true
        ),
        "javascript": SyntaxGrammar(
            keywords: words(
                """
                abstract any as async await boolean break case catch class const continue debugger declare default \
                delete do else enum export extends false finally for from function if implements import in \
                instanceof interface keyof let namespace never new null number of private protected public \
                readonly return static string super switch this throw true try type typeof undefined unknown var \
                void while with yield
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment,
            quotes: [Ascii.doubleQuote, Ascii.singleQuote, Ascii.backtick],
            multilineQuotes: [Ascii.backtick]
        ),
        "json": SyntaxGrammar(
            keywords: words("true false null"),
            lineComments: [slashes],
            blockComment: cBlockComment,
            quotes: [Ascii.doubleQuote],
            propertyBeforeColon: true
        ),
        "bash": SyntaxGrammar(
            keywords: words(
                """
                alias break case cd continue declare do done echo elif else esac eval exec exit export false fi \
                for function if in local readonly return select set shift source sudo then trap true unset until \
                while
                """
            ),
            lineComments: [hash]
        ),
        "c": SyntaxGrammar(
            keywords: words(
                """
                auto bool break case catch char class const const_cast constexpr continue default define delete do \
                double dynamic_cast else endif enum explicit extern false final float for friend goto if ifdef \
                ifndef include inline int long mutable namespace new noexcept NULL nullptr operator override \
                pragma private protected public register reinterpret_cast restrict return short signed sizeof \
                static static_cast struct switch template this throw true try typedef typename union unsigned \
                using virtual void volatile while
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment
        ),
        "rust": SyntaxGrammar(
            keywords: words(
                """
                as async await break const continue crate dyn else enum extern false fn for if impl in let loop \
                match mod move mut pub ref return self Self static struct super trait true type unsafe use where \
                while
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment,
            // A single quote is a lifetime far more often than a character literal.
            quotes: [Ascii.doubleQuote]
        ),
        "go": SyntaxGrammar(
            keywords: words(
                """
                break case chan const continue default defer else fallthrough false for func go goto if import \
                interface iota map nil package range return select struct switch true type var
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment,
            quotes: [Ascii.doubleQuote, Ascii.singleQuote, Ascii.backtick],
            multilineQuotes: [Ascii.backtick]
        ),
        "java": SyntaxGrammar(
            keywords: words(
                """
                abstract assert boolean break byte case catch char class const continue default do double else \
                enum extends false final finally float for goto if implements import instanceof int interface \
                long native new null package permits private protected public record return sealed short static \
                strictfp super switch synchronized this throw throws transient true try var void volatile while \
                yield
                """
            ),
            lineComments: [slashes],
            blockComment: cBlockComment
        ),
        "html": SyntaxGrammar(
            blockComment: (open: Array("<!--".utf8), close: Array("-->".utf8)),
            multilineQuotes: [Ascii.doubleQuote, Ascii.singleQuote],
            identifierExtras: [Ascii.minus, Ascii.colon],
            isMarkup: true
        ),
        "css": SyntaxGrammar(
            keywords: words("charset font-face import important keyframes media supports"),
            blockComment: cBlockComment,
            identifierExtras: [Ascii.minus],
            propertyBeforeColon: true
        ),
        "sql": SyntaxGrammar(
            keywords: words(
                """
                all alter and as asc begin between boolean by case check commit constraint create date default \
                delete desc distinct drop else end exists false foreign from full group having in index inner \
                insert int integer into is join key left like limit not null offset on or order outer primary \
                references returning right rollback select set table text then timestamp transaction true union \
                unique update values varchar view when where with
                """
            ),
            caseInsensitiveKeywords: true,
            lineComments: [dashes],
            blockComment: cBlockComment
        ),
        "yaml": SyntaxGrammar(
            keywords: words("true false null yes no on off"),
            caseInsensitiveKeywords: true,
            lineComments: [hash],
            identifierExtras: [Ascii.minus, Ascii.dot],
            propertyBeforeColon: true
        ),
        "lean": SyntaxGrammar(
            keywords: words(
                """
                abbrev apply at attribute axiom by calc cases catch class constructor decide def deriving do else \
                end exact example exists forall from fun have if import in induction inductive infix infixl \
                infixr instance intro intros lemma let linarith macro match mutual namespace noncomputable \
                norm_num notation obtain omega open partial private Prop protected rcases refine return rfl ring \
                rw section set_option show simp Sort sorry structure syntax then theorem throw trivial try Type \
                unfold universe unless use using variable where while with λ ∀ ∃
                """
            ),
            lineComments: [dashes],
            blockComment: (open: Array("/-".utf8), close: Array("-/".utf8)),
            quotes: [Ascii.doubleQuote],
            identifierExtras: [Ascii.singleQuote]
        ),
    ]
}
