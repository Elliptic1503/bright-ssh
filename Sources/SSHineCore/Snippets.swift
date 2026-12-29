import Foundation

public enum SnippetError: LocalizedError, Equatable {
    case noName, noCommand, controlCharacter

    public var errorDescription: String? {
        switch self {
        case .noName: "Give the snippet a name."
        case .noCommand: "Type the command to save."
        case .controlCharacter: "The command contains an invisible control character. Type it instead of pasting it."
        }
    }
}

/// A saved command. It's stored as plain text, so it's no place for a password.
public struct Snippet: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// Never ends in a line break, so that inserting it doesn't run it.
    public let command: String

    public init(id: UUID = UUID(), name: String, command: String) throws(SnippetError) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .noName }
        // A space at the start stays: it keeps a command out of the shell's history.
        let lines = command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let last = lines.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { throw .noCommand }
        let command = lines[...last].joined(separator: "\n")
        guard !(name + command).unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" }) else {
            throw .controlCharacter
        }
        self.id = id
        self.name = name
        self.command = command
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id), name: values.decode(String.self, forKey: .name),
                      command: values.decode(String.self, forKey: .command))
    }

    public func matches(search: String) -> Bool {
        let words = search.split(separator: " ")
        return words.allSatisfy { name.localizedStandardContains($0) || command.localizedStandardContains($0) }
    }
}
