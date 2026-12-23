import Foundation

/// A mistake in how the tool was called. It is answered with the sentence and the exit
/// status 2, and nothing is done.
struct UsageError: Error, Hashable {
    var message: String
}

/// One option a command takes.
struct Option: Hashable {
    enum Kind: Hashable {
        /// Present or not: `--dry-run`.
        case flag
        /// Always followed by a value: `--model <repository>`.
        case value
        /// May be followed by a value: `--watch` or `--watch <folder>`. The next argument
        /// is its value unless it begins with a hyphen.
        case optionalValue
    }

    var name: String
    var kind: Kind

    static func flag(_ name: String) -> Option { Option(name: name, kind: .flag) }
    static func value(_ name: String) -> Option { Option(name: name, kind: .value) }
    static func optionalValue(_ name: String) -> Option { Option(name: name, kind: .optionalValue) }
}

/// A command's arguments, read against the options it takes.
///
/// An option is written `--name`, its value as the next argument or after an equals sign
/// (`--model=repository`). `-h` is `--help`. Anything that is not an option or an option's
/// value is refused: no command here takes a bare argument, so one is a mistake, most often
/// a path with a space in it that was not quoted.
struct Arguments: Hashable {
    private(set) var present: Set<String> = []
    private(set) var values: [String: [String]] = [:]

    func has(_ name: String) -> Bool { present.contains(name) }
    /// The option's value: the last one given.
    func value(_ name: String) -> String? { values[name]?.last }
    func all(_ name: String) -> [String] { values[name] ?? [] }

    init(_ arguments: [String], options: [Option]) throws(UsageError) {
        var index = 0
        while index < arguments.count {
            var token = arguments[index]
            index += 1
            if token == "-h" { token = "--help" }
            guard token.hasPrefix("--"), token.count > 2 else {
                throw UsageError(message: "Unexpected argument: \(token). Put a path with spaces in quotes.")
            }
            let parts = token.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            let attached = parts.count == 2 ? String(parts[1]) : nil
            guard let option = options.first(where: { $0.name == name }) else {
                throw UsageError(message: "Unknown option: --\(name).")
            }
            present.insert(name)
            switch option.kind {
            case .flag:
                guard attached == nil else { throw UsageError(message: "--\(name) takes no value.") }
            case .value:
                if let attached {
                    values[name, default: []].append(attached)
                } else if index < arguments.count {
                    values[name, default: []].append(arguments[index])
                    index += 1
                } else {
                    throw UsageError(message: "--\(name) needs a value.")
                }
            case .optionalValue:
                if let attached {
                    values[name, default: []].append(attached)
                } else if index < arguments.count, !arguments[index].hasPrefix("-") {
                    values[name, default: []].append(arguments[index])
                    index += 1
                }
            }
        }
    }
}
