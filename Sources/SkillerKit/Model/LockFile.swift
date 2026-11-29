import Foundation

/// Everything needed to rebuild the workspace from scratch.
public struct LockFile: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Always sorted by `name` so the file diffs cleanly.
    public var skills: [LockedSkill]

    public init(version: Int = LockFile.currentVersion, skills: [LockedSkill] = []) {
        self.version = version
        self.skills = skills.sorted { $0.name < $1.name }
    }

    public subscript(name: String) -> LockedSkill? {
        skills.first { $0.name == name }
    }

    public mutating func upsert(_ skill: LockedSkill) {
        skills.removeAll { $0.name == skill.name }
        skills.append(skill)
        skills.sort { $0.name < $1.name }
    }

    @discardableResult
    public mutating func remove(name: String) -> LockedSkill? {
        guard let index = skills.firstIndex(where: { $0.name == name }) else { return nil }
        return skills.remove(at: index)
    }

    /// Repositories still referenced by at least one skill.
    public var referencedRepos: Set<String> {
        Set(skills.filter { $0.origin == .git }.map(\.cloneKey))
    }

    /// Git entries grouped by the clone they share, in lock order.
    ///
    /// The commit is a property of the clone, not of the skill: every skill from one
    /// repository is a path into the same working tree, so they can only ever sit at one commit.
    public var skillsByClone: [(key: String, skills: [LockedSkill])] {
        var order: [String] = []
        var groups: [String: [LockedSkill]] = [:]
        for skill in skills where skill.origin == .git {
            if groups[skill.cloneKey] == nil { order.append(skill.cloneKey) }
            groups[skill.cloneKey, default: []].append(skill)
        }
        return order.map { ($0, groups[$0] ?? []) }
    }

    /// Moves every entry sharing `cloneKey` to `commit`, recording where each came from.
    ///
    /// - Returns: the names of the entries that actually moved.
    @discardableResult
    public mutating func moveClone(_ cloneKey: String, to commit: String, except excluded: Set<String> = []) -> [String] {
        var moved: [String] = []
        for var skill in skills where skill.origin == .git && skill.cloneKey == cloneKey
            && !excluded.contains(skill.name) && skill.commit != commit {
            skill.previousCommit = skill.commit.isEmpty ? skill.previousCommit : skill.commit
            skill.commit = commit
            upsert(skill)
            moved.append(skill.name)
        }
        return moved
    }
}

/// Which of the three places a recorded licence value came from.
public enum LicenseSource: String, Codable, Sendable {
    /// The `license:` field in the skill's own `SKILL.md`. Most specific.
    case manifest
    /// The community registry's classification of the containing repository.
    case registry
    /// A licence file in the clone. Only its presence is recorded, never a guessed SPDX id.
    case repositoryFile
}

/// Where a skill's content came from.
public enum SkillOrigin: String, Codable, Sendable {
    /// Cloned from a repository into `downloads/`; `installs/<name>` is a symlink into it.
    case git
    /// Adopted from a directory the user already had; `installs/<name>` *is* the content.
    case local
}

public struct LockedSkill: Codable, Sendable, Equatable {
    /// Directory name under `installs/`. Unique across the workspace.
    public var name: String
    public var origin: SkillOrigin
    public var host: String
    public var owner: String
    public var repo: String
    /// Path of the skill directory relative to the repository root.
    public var skillPath: String
    /// The ref that was requested, if any. `nil` means default branch.
    public var gitRef: String?
    /// The commit the clone was resolved to.
    public var commit: String
    /// The commit this skill was locked at before the last update moved it, so `rollback` has
    /// somewhere to go. Only one step is kept: an update is undone, not replayed backwards.
    public var previousCommit: String?
    /// Group directories under `skills/` linking to this skill.
    public var groups: [String]
    public var installedAt: Date

    /// Resolved licence, and where the value came from. Recorded at install time so an audit
    /// does not have to re-clone or re-query anything.
    public var license: String?
    public var licenseSource: LicenseSource?
    /// The registry's own classification, e.g. `permissive` / `restricted`.
    public var distribution: String?
    /// Name of the licence file found in the clone, as evidence. No SPDX guessing.
    public var licenseFile: String?

    public init(
        name: String,
        origin: SkillOrigin = .git,
        host: String = "",
        owner: String = "",
        repo: String = "",
        skillPath: String = "",
        gitRef: String? = nil,
        commit: String = "",
        previousCommit: String? = nil,
        groups: [String] = [],
        installedAt: Date = Date(),
        license: String? = nil,
        licenseSource: LicenseSource? = nil,
        distribution: String? = nil,
        licenseFile: String? = nil
    ) {
        self.name = name
        self.origin = origin
        self.host = host
        self.owner = SkillRef.canonicalName(owner, host: host)
        self.repo = SkillRef.canonicalName(repo, host: host)
        self.skillPath = skillPath
        self.gitRef = gitRef
        self.commit = commit
        self.previousCommit = previousCommit
        self.groups = groups.sorted()
        self.installedAt = installedAt
        self.license = license
        self.licenseSource = licenseSource
        self.distribution = distribution
        self.licenseFile = licenseFile
    }

    /// An adopted skill has no upstream, so `origin` is written explicitly but tolerated as
    /// absent when reading a lock file written before the field existed.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        origin = try container.decodeIfPresent(SkillOrigin.self, forKey: .origin) ?? .git
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        // Lock files written before names were canonical may spell one clone two ways.
        owner = SkillRef.canonicalName(try container.decodeIfPresent(String.self, forKey: .owner) ?? "", host: host)
        repo = SkillRef.canonicalName(try container.decodeIfPresent(String.self, forKey: .repo) ?? "", host: host)
        skillPath = try container.decodeIfPresent(String.self, forKey: .skillPath) ?? ""
        gitRef = try container.decodeIfPresent(String.self, forKey: .gitRef)
        commit = try container.decodeIfPresent(String.self, forKey: .commit) ?? ""
        previousCommit = try container.decodeIfPresent(String.self, forKey: .previousCommit)
        groups = try container.decodeIfPresent([String].self, forKey: .groups) ?? []
        installedAt = try container.decodeIfPresent(Date.self, forKey: .installedAt) ?? Date()
        license = try container.decodeIfPresent(String.self, forKey: .license)
        licenseSource = try container.decodeIfPresent(LicenseSource.self, forKey: .licenseSource)
        distribution = try container.decodeIfPresent(String.self, forKey: .distribution)
        licenseFile = try container.decodeIfPresent(String.self, forKey: .licenseFile)
    }

    /// Whether the licence is unclear enough to warrant a look before shipping anything
    /// derived from this skill.
    public var needsLicenseReview: Bool {
        guard let license, !license.isEmpty else { return true }
        return license == "NOASSERTION" || distribution == "restricted"
    }

    public var ref: SkillRef {
        SkillRef(host: host, owner: owner, repo: repo, skillID: skillPath, gitRef: gitRef)
    }

    /// `<host>/<owner>/<repo>` — identifies the clone under `downloads/`.
    public var cloneKey: String { "\(host)/\(owner)/\(repo)" }

    public var repoSlug: String {
        origin == .local ? "(local)" : ref.repoSlug
    }

    /// How the source is shown in listings: `owner/repo/skill-path`, or `(local)`.
    public var sourceDescription: String {
        guard origin == .git else { return "(local)" }
        return skillPath.isEmpty ? repoSlug : "\(repoSlug)/\(skillPath)"
    }
}

// MARK: - Persistence

extension LockFile {
    public static func read(from url: URL) throws -> LockFile {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return LockFile()
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return LockFile() }
        return try Self.decoder.decode(LockFile.self, from: data)
    }

    public func write(to url: URL) throws {
        let data = try Self.encoder.encode(self)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Workspace-level settings. Kept deliberately small; everything here has a working default.
public struct WorkspaceConfig: Codable, Sendable, Equatable {
    /// v2 added the community registry as a source.
    public static let currentVersion = 2

    public var version: Int
    /// Registries consulted by `search` when `--source` is not given.
    public var defaultSources: [SkillSearchResult.Origin]
    /// `git clone --depth`. `nil` clones the full history.
    public var cloneDepth: Int?

    public init(
        version: Int = WorkspaceConfig.currentVersion,
        defaultSources: [SkillSearchResult.Origin] = SkillSearchResult.Origin.allCases,
        cloneDepth: Int? = 1
    ) {
        self.version = version
        self.defaultSources = defaultSources
        self.cloneDepth = cloneDepth
    }

    public static func read(from url: URL) throws -> WorkspaceConfig {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return WorkspaceConfig()
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return WorkspaceConfig() }
        return try LockFile.decoder.decode(WorkspaceConfig.self, from: data)
    }

    /// Brings an older config up to the current version.
    ///
    /// A workspace created before a source existed would silently never use it, so a version
    /// bump adopts any sources it does not know yet. Reading stays free of side effects —
    /// `Workspace` decides when to persist the result.
    ///
    /// - Returns: whether anything changed.
    public mutating func migrate() -> Bool {
        guard version < Self.currentVersion else { return false }
        let known = Set(defaultSources)
        defaultSources += SkillSearchResult.Origin.allCases.filter { !known.contains($0) }
        version = Self.currentVersion
        return true
    }

    public func write(to url: URL) throws {
        let data = try LockFile.encoder.encode(self)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}
