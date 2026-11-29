import Foundation

/// `.agents/skills.json` — the checked-in record of which skills a project uses and how.
///
/// The workspace lock describes one machine; this file describes a project, so that people
/// who do not use skiller, or use it with a different workspace, still end up with the same
/// skills. Every entry has a mode:
///
/// - `vendor`: the content is copied into `.agents/skills/<name>/` and checked in. Works after
///   `git clone` without any tool. `hash` detects edits made to the copy since.
/// - `link`: only source and pinned commit are checked in; each machine restores the link with
///   `skiller install` or the generated `scripts/install-skills.sh`.
/// - `local`: the skill belongs to the project and lives in `.agents/skills/<name>/`. skiller
///   only links it into `.claude/skills/`.
public struct ProjectManifest: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public enum Mode: String, Codable, Sendable {
        case vendor
        case link
        case local
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var mode: Mode
        /// `<host>/<owner>/<repo>[/<skill path>]`, the form `SkillRef(parsing:)` reads back.
        public var source: String?
        /// The ref that was requested when the skill was added, if any.
        public var ref: String?
        public var commit: String?
        /// Content hash of a vendored copy, `sha256:<hex>`.
        public var hash: String?
        public var license: String?

        public init(
            mode: Mode,
            source: String? = nil,
            ref: String? = nil,
            commit: String? = nil,
            hash: String? = nil,
            license: String? = nil
        ) {
            self.mode = mode
            self.source = source
            self.ref = ref
            self.commit = commit
            self.hash = hash
            self.license = license
        }

        /// Where to fetch the skill from, at its requested ref.
        public var skillRef: SkillRef? {
            guard let source, var ref = try? SkillRef(parsing: source) else { return nil }
            ref.gitRef = self.ref
            return ref
        }
    }

    public var version: Int
    public var skills: [String: Entry]

    public init(version: Int = ProjectManifest.currentVersion, skills: [String: Entry] = [:]) {
        self.version = version
        self.skills = skills
    }

    /// Hand-written files may leave out the version.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        skills = try container.decodeIfPresent([String: Entry].self, forKey: .skills) ?? [:]
    }

    public subscript(name: String) -> Entry? {
        get { skills[name] }
        set { skills[name] = newValue }
    }

    /// Names in the given mode, sorted.
    public func names(_ mode: Mode) -> [String] {
        skills.filter { $0.value.mode == mode }.map(\.key).sorted()
    }

    /// The `source` value for a locked skill, or `nil` for an adopted one, which has nowhere
    /// to be fetched from.
    public static func source(for locked: LockedSkill) -> String? {
        guard locked.origin == .git else { return nil }
        let repository = "\(locked.host)/\(locked.owner)/\(locked.repo)"
        return locked.skillPath.isEmpty ? repository : "\(repository)/\(locked.skillPath)"
    }

    // MARK: - Persistence

    public struct ReadError: Error, CustomStringConvertible {
        public var path: String
        public var reason: String
        public var description: String {
            "\(path) could not be read: \(reason). Fix the JSON by hand; skiller will not overwrite it."
        }
    }

    /// `nil` when the file does not exist. A file that exists but does not parse throws rather
    /// than reading as empty — writing back an empty manifest would wipe the project's record.
    ///
    /// The file is checked in, so it can arrive in anyone's pull request. Names become paths
    /// under `.claude/skills/` and `.agents/skills/`, sources become paths under `downloads/`,
    /// and commits are handed to git — so all of them are validated here, once, rather than
    /// trusted wherever they are used.
    public static func read(from url: URL) throws -> ProjectManifest? {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let manifest: ProjectManifest
        do {
            let data = try Data(contentsOf: url)
            manifest = try JSONDecoder().decode(ProjectManifest.self, from: data)
        } catch {
            throw ReadError(path: path, reason: "\(error)")
        }
        if let problem = manifest.validationProblem {
            throw ReadError(path: path, reason: problem)
        }
        return manifest
    }

    /// The first entry that could escape the directories it is meant for, described.
    var validationProblem: String? {
        for (name, entry) in skills.sorted(by: { $0.key < $1.key }) {
            guard Self.isSafeComponent(name) else {
                return "'\(name)' is not a valid skill name (one path component of letters, digits, '.', '_', '-', '@', '+')"
            }
            if let commit = entry.commit, !Self.isCommit(commit) {
                return "'\(name)': commit '\(commit)' is not a hexadecimal SHA"
            }
            if let source = entry.source, !Self.isSafeSource(source) {
                return "'\(name)': source '\(source)' must be <host>/<owner>/<repo>[/<path>] without '.' or '..' segments"
            }
            if let ref = entry.ref, ref.hasPrefix("-") || ref.contains("..") || ref.isEmpty {
                return "'\(name)': ref '\(ref)' is not a valid git ref"
            }
        }
        return nil
    }

    /// A single, ordinary path component: no separators, not `.` or `..`, and not starting
    /// with `-` or `.`, which a shell or git would read as an option or a hidden entry.
    static func isSafeComponent(_ value: String) -> Bool {
        guard let first = value.first, first != "-", first != "." else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@+"))
        return value.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }

    /// Host, owner and repo become directories of their own under `downloads/`, so they get
    /// the strict check. The skill path only ever sits inside the clone, and repositories do
    /// keep skills in hidden directories such as `.claude/skills/x` — so there a leading dot
    /// is fine, as it is in the generated install script.
    static func isSafeSource(_ source: String) -> Bool {
        let parts = source.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts.prefix(3).allSatisfy(isSafeComponent) else { return false }
        return parts.dropFirst(3).allSatisfy(isSafePathComponent)
    }

    static func isSafePathComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", !value.hasPrefix("-") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@+"))
        return value.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }

    static func isCommit(_ value: String) -> Bool {
        (7...64).contains(value.count) && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(contentsOf: Array("\n".utf8))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
