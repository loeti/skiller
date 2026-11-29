import Foundation

/// A reference to a skill (or to every skill in a repository).
///
/// Accepted textual forms:
/// - `owner/repo`                              — every skill in the repository
/// - `owner/repo/skill-id`                     — one skill; the identifier may be a nested
///                                               path such as `skills/swiftui`
/// - `owner/repo@main`, `owner/repo/skill@v2`  — with an explicit git ref
/// - `https://github.com/owner/repo`
/// - `https://github.com/owner/repo/tree/main/skills/swiftui`
/// - `git@github.com:owner/repo.git`, `ssh://git@host/owner/repo.git`
/// - other forges by URL: `https://codeberg.org/owner/repo/src/branch/main/skills/x` (Forgejo,
///   Gitea), `https://gitlab.com/owner/repo/-/tree/main/skills/x` (GitLab)
/// - `codeberg.org/owner/repo[/skill-id]` — a host prefix, recognisable because GitHub owner
///   names cannot contain a dot
public struct SkillRef: Sendable, Hashable, Codable {
    public var host: String
    public var owner: String
    public var repo: String
    /// `nil` means "every skill in the repository".
    public var skillID: String?
    /// Branch, tag or commit. `nil` means the repository's default branch.
    public var gitRef: String?

    public init(host: String = SkillRef.defaultHost, owner: String, repo: String, skillID: String? = nil, gitRef: String? = nil) {
        self.host = host
        self.owner = Self.canonicalName(owner, host: host)
        self.repo = Self.canonicalName(repo, host: host)
        self.skillID = skillID
        self.gitRef = gitRef
    }

    /// `last-search.json` stores refs as registries spelled them; decoding goes through `init`
    /// so they are canonical like every other ref.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            host: try container.decodeIfPresent(String.self, forKey: .host) ?? Self.defaultHost,
            owner: try container.decode(String.self, forKey: .owner),
            repo: try container.decode(String.self, forKey: .repo),
            skillID: try container.decodeIfPresent(String.self, forKey: .skillID),
            gitRef: try container.decodeIfPresent(String.self, forKey: .gitRef)
        )
    }

    public static let defaultHost = "github.com"

    /// An owner or repository name as skiller stores it.
    ///
    /// GitHub ignores case in both, and registries spell them as they please —
    /// `AvdLee/Xcode-Build-Optimization-Agent-Skill` and `avdlee/xcode-build-optimization-agent-skill`
    /// are one repository. The lock keys clones on these names and `downloads/` paths are built
    /// from them, so two spellings became two clones in the lock but, on a case-insensitive file
    /// system, one directory, whose commit only one of the two then followed. Other hosts may
    /// well be case-sensitive, so their names are kept as written.
    public static func canonicalName(_ name: String, host: String) -> String {
        host == defaultHost ? name.lowercased() : name
    }

    /// `owner/repo` — identifies the clone, independent of which skill is wanted. Prefixed with
    /// the host for anything but GitHub, where `owner/repo` alone would be ambiguous.
    public var repoSlug: String {
        host == Self.defaultHost ? "\(owner)/\(repo)" : "\(host)/\(owner)/\(repo)"
    }

    /// Whether the GitHub-only registries can know anything about this repository.
    public var isOnGitHub: Bool { host == Self.defaultHost }

    /// Stable identity used for deduplication and display: `owner/repo[/skill-id]`.
    public var canonical: String {
        if let skillID { return "\(repoSlug)/\(skillID)" }
        return repoSlug
    }

    /// The last path component of the skill identifier — the default install name.
    public var defaultInstallName: String {
        guard let skillID, !skillID.isEmpty else { return repo }
        return skillID.split(separator: "/").last.map(String.init) ?? repo
    }

    public var cloneURL: URL? {
        URL(string: "https://\(host)/\(owner)/\(repo).git")
    }
}

extension SkillRef: CustomStringConvertible {
    public var description: String {
        gitRef.map { "\(canonical)@\($0)" } ?? canonical
    }
}

// MARK: - Parsing

extension SkillRef {
    public enum ParseError: Error, CustomStringConvertible, Equatable {
        case empty
        case notEnoughComponents(String)
        case nestedNamespace(String)

        public var description: String {
            switch self {
            case .empty:
                "Empty skill reference."
            case .notEnoughComponents(let input):
                "'\(input)' is not a valid skill reference. Expected 'owner/repo' or 'owner/repo/skill-id'."
            case .nestedNamespace(let input):
                """
                '\(input)' lives in a nested group, which is not supported yet. Clone it yourself \
                and use `skiller adopt` instead.
                """
            }
        }
    }

    public init(parsing input: String) throws {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("ssh://") {
            try self.init(parsingURL: trimmed)
        } else if trimmed.contains("@") && trimmed.contains(":") {
            try self.init(parsingSCPStyle: trimmed)
        } else {
            try self.init(parsingSlug: trimmed)
        }
    }

    /// `[host/]owner/repo[/skill/path][@ref]`
    private init(parsingSlug input: String) throws {
        var body = input
        var ref: String?
        // Only split on the last '@' so that a ref containing '@' still round-trips.
        if let atIndex = body.lastIndex(of: "@"), atIndex != body.startIndex {
            ref = String(body[body.index(after: atIndex)...])
            body = String(body[..<atIndex])
        }

        var components = body.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // GitHub owner names are letters, digits and hyphens, so a dot in the first component
        // can only be a host. That is also how a manifest spells its sources.
        var host = Self.defaultHost
        if components.count >= 3, components[0].contains(".") {
            host = Self.normalizedHost(components.removeFirst())
        }
        guard components.count >= 2 else { throw ParseError.notEnoughComponents(input) }

        let skill = components.count > 2 ? components[2...].joined(separator: "/") : nil
        self.init(
            host: host,
            owner: components[0],
            repo: Self.strippingGitSuffix(components[1]),
            skillID: skill,
            gitRef: ref?.isEmpty == true ? nil : ref
        )
    }

    /// A web or `ssh://` URL. Web URLs may point into the tree; each forge spells that
    /// differently:
    ///
    /// - GitHub:          `/owner/repo/tree/<ref>/<path>`, `/blob/<ref>/<path>`
    /// - Forgejo, Gitea:  `/owner/repo/src/branch/<ref>/<path>` (also `tag`, `commit`)
    /// - GitLab:          `/owner/repo/-/tree/<ref>/<path>`, `/-/blob/<ref>/<path>`
    ///
    /// Branch names containing a slash cannot be told apart from the path in any of these
    /// forms; the first component is taken as the ref, as the forges' own URL parsers do.
    private init(parsingURL input: String) throws {
        guard let url = URL(string: input), let rawHost = url.host() else {
            throw ParseError.notEnoughComponents(input)
        }
        let host = Self.normalizedHost(rawHost)

        var components = url.pathComponents.filter { $0 != "/" }
        // GitLab puts '-' between the project and the route. Anything before it is the
        // project path, which for a nested group is longer than owner/repo.
        if let dash = components.firstIndex(of: "-"), dash > 2 {
            throw ParseError.nestedNamespace(input)
        }
        guard components.count >= 2 else { throw ParseError.notEnoughComponents(input) }

        let owner = components.removeFirst()
        let repo = Self.strippingGitSuffix(components.removeFirst())

        // A GitLab project in a nested group needs no '-' when the URL ends at the project:
        // `gitlab.com/group/subgroup/project` would otherwise read as repository `subgroup`.
        // GitHub has no nesting, and its other pages (`/issues`, …) are not worth refusing.
        if host != Self.defaultHost, url.scheme != "ssh",
           let next = components.first, !["-", "tree", "blob", "src"].contains(next) {
            throw ParseError.nestedNamespace(input)
        }

        if components.first == "-" { components.removeFirst() }

        var gitRef: String?
        var treePath: [String]?
        switch components.first {
        case "tree", "blob":
            components.removeFirst()
            if !components.isEmpty { gitRef = components.removeFirst() }
            treePath = components
        case "src":
            components.removeFirst()
            if let kind = components.first, ["branch", "tag", "commit"].contains(kind) {
                components.removeFirst()
            }
            if !components.isEmpty { gitRef = components.removeFirst() }
            treePath = components
        default:
            // A bare repository URL, or an ssh:// URL with the skill path appended.
            if url.scheme == "ssh", !components.isEmpty { treePath = components }
        }

        var skillID: String?
        if var path = treePath, !path.isEmpty {
            // A link may point at the SKILL.md itself; the skill is its directory.
            if path.last?.caseInsensitiveCompare(SkillManifest.fileName) == .orderedSame {
                path.removeLast()
            }
            skillID = path.isEmpty ? nil : path.joined(separator: "/")
        }

        self.init(host: host, owner: owner, repo: repo, skillID: skillID, gitRef: gitRef)
    }

    /// `git@host:owner/repo.git`
    private init(parsingSCPStyle input: String) throws {
        guard let colonIndex = input.firstIndex(of: ":") else {
            throw ParseError.notEnoughComponents(input)
        }
        let hostPart = String(input[..<colonIndex])
        let pathPart = String(input[input.index(after: colonIndex)...])
        let host = Self.normalizedHost(hostPart.split(separator: "@").last.map(String.init) ?? hostPart)

        let components = pathPart.split(separator: "/").map(String.init)
        guard components.count >= 2 else { throw ParseError.notEnoughComponents(input) }
        self.init(
            host: host,
            owner: components[0],
            repo: Self.strippingGitSuffix(components[1]),
            skillID: components.count > 2 ? components[2...].joined(separator: "/") : nil
        )
    }

    private static func strippingGitSuffix(_ name: String) -> String {
        name.hasSuffix(".git") ? String(name.dropLast(4)) : name
    }

    /// Lower-cased, without `www.`, so one repository never gets two clones.
    private static func normalizedHost(_ host: String) -> String {
        let lowered = host.lowercased()
        return lowered.hasPrefix("www.") ? String(lowered.dropFirst(4)) : lowered
    }
}
