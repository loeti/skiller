import Foundation

/// Materialises a resolved set of skills as flat symlinks in a project's `.claude/skills/`.
///
/// The workspace stays the single copy of every skill; a project only ever gets links into it.
/// Links are absolute, because a project and its workspace are independent trees — see
/// `LinkManager.LinkStyle`.
public struct ProjectApplier: Sendable {
    public static let claudeDirectoryName = ".claude"
    public static let skillsSubdirectory = "skills"
    /// The block in `.gitignore` that `apply` owns. Everything outside it is the project's.
    public static let gitignoreBlockStart = "# >>> skiller"
    public static let gitignoreBlockEnd = "# <<< skiller"
    /// What older versions appended to `.gitignore` instead of a block.
    public static let legacyGitignoreEntry = ".claude/"

    public let projectRoot: URL
    /// The workspace directory a link must point into to count as ours.
    public let installsDirectory: URL

    public init(projectRoot: URL, installsDirectory: URL) {
        self.projectRoot = projectRoot.standardizedFileURL
        self.installsDirectory = installsDirectory.standardizedFileURL
    }

    public init(projectRoot: URL, workspace: Workspace) {
        self.init(projectRoot: projectRoot, installsDirectory: workspace.layout.installsDirectory)
    }

    public var claudeDirectory: URL {
        projectRoot.appending(path: Self.claudeDirectoryName, directoryHint: .isDirectory)
    }

    public var skillsDirectory: URL {
        claudeDirectory.appending(path: Self.skillsSubdirectory, directoryHint: .isDirectory)
    }

    public var gitignoreFile: URL {
        projectRoot.appending(path: ".gitignore", directoryHint: .notDirectory)
    }

    // MARK: - Report

    public enum GitignoreOutcome: Sendable, Equatable {
        case created
        /// The skiller block was added, changed or removed.
        case updated
        case unchanged
        /// No `.gitignore`, and nothing suggesting this directory is a git working tree.
        case skippedNoRepository
        case disabled
    }

    /// What happened to a line that ignores all of `.claude/`, as older versions wrote it.
    public enum LegacyGitignoreEntry: Sendable, Equatable {
        case none
        /// Replaced by the block: `.claude/` held nothing but skill links.
        case migrated
        /// Left alone, because `.claude/` holds more than skill links and the line may be the
        /// project's own decision. It still hides everything the block leaves out.
        case kept
    }

    public struct Report: Sendable {
        public var created: [String] = []
        public var updated: [String] = []
        public var unchanged: [String] = []
        /// Symlinks `--clean` took out before applying.
        public var removed: [String] = []
        /// Links from an earlier `apply` that these groups no longer contain. Reported rather
        /// than deleted, because a project may well be applying several group sets on purpose.
        public var stale: [String] = []
        /// Names where a real file or directory occupies the link path. Never touched.
        public var blocked: [String] = []
        public var gitignore: GitignoreOutcome = .disabled
        public var legacyGitignoreEntry: LegacyGitignoreEntry = .none

        public var madeChanges: Bool {
            !created.isEmpty || !updated.isEmpty || !removed.isEmpty
                || gitignore == .updated || gitignore == .created
        }
    }

    // MARK: - Apply

    /// - Parameter clean: remove every symlink already in `.claude/skills/` first. Real files
    ///   and directories are never removed, with or without this flag — `LinkManager` refuses.
    /// - Parameter dryRun: compute the same report without touching the filesystem.
    public func apply(
        _ skills: [ResolvedSkill],
        clean: Bool = false,
        dryRun: Bool = false,
        updateGitignore: Bool = true
    ) throws -> Report {
        var report = Report()
        let applied = Set(skills.map(\.name))

        // Snapshot before anything changes, so `stale` describes what was there on arrival.
        let existingLinks = LinkManager.symlinks(in: skillsDirectory)

        if clean {
            for link in existingLinks {
                if !dryRun { try LinkManager.removeLink(at: link) }
                // A link that is about to be recreated is not a removal worth reporting; it
                // shows up below as created or unchanged.
                if !applied.contains(link.lastPathComponent) {
                    report.removed.append(link.lastPathComponent)
                }
            }
        }

        if !dryRun {
            try FileManager.default.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
        }

        // A dry run leaves the links in place, so `--clean` has to be simulated for the report
        // to match what a real run would print.
        let clearedInDryRun: Set<String> = clean && dryRun
            ? Set(existingLinks.map(\.lastPathComponent))
            : []

        for skill in skills {
            let link = skillsDirectory.appending(path: skill.name, directoryHint: .notDirectory)
            var state = LinkManager.state(of: link, expectedTarget: skill.installPath, style: .absolute)
            if clearedInDryRun.contains(skill.name) { state = .missing }

            switch state {
            case .correct:
                report.unchanged.append(skill.name)
                continue
            case .missing:
                report.created.append(skill.name)
            case .wrongTarget, .broken:
                report.updated.append(skill.name)
            case .occupiedByRealPath:
                report.blocked.append(skill.name)
                continue
            }

            if !dryRun {
                try LinkManager.createLink(
                    at: link,
                    to: skill.installPath,
                    replaceExisting: true,
                    style: .absolute
                )
            }
        }

        if !clean {
            for link in existingLinks where !applied.contains(link.lastPathComponent) {
                guard isManaged(link) else { continue }
                report.stale.append(link.lastPathComponent)
            }
        }

        if updateGitignore {
            // What will be a machine-local link once this run is done: our links that were
            // already there and survive, plus the ones this run leaves in place.
            let surviving = existingLinks
                .filter { isManaged($0) && !report.removed.contains($0.lastPathComponent) }
                .map(\.lastPathComponent)
            let applied = report.created + report.updated + report.unchanged
            (report.gitignore, report.legacyGitignoreEntry) = try self.updateGitignore(
                ignoring: Set(surviving + applied),
                dryRun: dryRun
            )
        }
        return report
    }

    /// Whether a link in `.claude/skills/` was put there by this workspace, i.e. points at one
    /// of its installs. Anything else in that directory belongs to the project and is left alone.
    public func isManaged(_ link: URL) -> Bool {
        guard let destination = LinkManager.resolvedDestination(of: link) else { return false }
        return LinkManager.samePath(destination.deletingLastPathComponent(), installsDirectory)
    }

    // MARK: - .gitignore

    /// Writes the skiller block in `.gitignore` so that it lists exactly `names`.
    ///
    /// Only the links are ignored, not `.claude/` as a whole: they point into a machine-local
    /// workspace and would dangle in every other clone, but the rest of `.claude/` —
    /// `settings.json`, skills checked in on purpose — is the project's to version.
    func updateGitignore(
        ignoring names: Set<String>,
        dryRun: Bool
    ) throws -> (GitignoreOutcome, LegacyGitignoreEntry) {
        let path = gitignoreFile.path(percentEncoded: false)
        let exists = FileManager.default.fileExists(atPath: path)

        guard exists else {
            guard !names.isEmpty else { return (.unchanged, .none) }
            // Creating a .gitignore somewhere that is not a repository would just be litter.
            guard isGitWorkingTree else { return (.skippedNoRepository, .none) }
            if !dryRun {
                try Self.rewriteGitignore("", ignoring: names, dropLegacyEntry: false)
                    .write(to: gitignoreFile, atomically: true, encoding: .utf8)
            }
            return (.created, .none)
        }

        let contents = (try? String(contentsOf: gitignoreFile, encoding: .utf8)) ?? ""
        var legacy = LegacyGitignoreEntry.none
        if Self.ignoresClaudeDirectory(contents) {
            legacy = Self.hasLegacyEntry(contents) && claudeDirectoryHoldsOnlyLinks ? .migrated : .kept
        }

        let rewritten = Self.rewriteGitignore(contents, ignoring: names, dropLegacyEntry: legacy == .migrated)
        guard rewritten != contents else { return (.unchanged, legacy) }
        if !dryRun {
            try rewritten.write(to: gitignoreFile, atomically: true, encoding: .utf8)
        }
        return (.updated, legacy)
    }

    /// `contents` with the skiller block replaced by one listing `names`, or removed when there
    /// are none. The block stays where it was, so a project that moved it keeps its order.
    static func rewriteGitignore(_ contents: String, ignoring names: Set<String>, dropLegacyEntry: Bool) -> String {
        var lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A trailing newline shows up as one empty last element; it is put back at the end.
        if lines.last == "" { lines.removeLast() }

        var insertionIndex: Int?
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == gitignoreBlockStart }) {
            let end = lines[start...].firstIndex { $0.trimmingCharacters(in: .whitespaces) == gitignoreBlockEnd }
            lines.removeSubrange(start...(end ?? start))
            insertionIndex = start
        }

        if dropLegacyEntry {
            for index in lines.indices.reversed()
            where lines[index].trimmingCharacters(in: .whitespaces) == legacyGitignoreEntry {
                lines.remove(at: index)
                if let insertion = insertionIndex, index < insertion { insertionIndex = insertion - 1 }
            }
        }

        if !names.isEmpty {
            let block = [gitignoreBlockStart]
                + names.sorted().map { "\(claudeDirectoryName)/\(skillsSubdirectory)/\(gitignoreEscaped($0))" }
                + [gitignoreBlockEnd]
            lines.insert(contentsOf: block, at: insertionIndex ?? lines.count)
        }

        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// A file name as a literal gitignore pattern: glob characters, a leading `#` or `!` and
    /// trailing spaces would otherwise change what the line matches.
    static func gitignoreEscaped(_ name: String) -> String {
        var escaped = ""
        for character in name {
            if "*?[]\\".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        if let first = escaped.first, first == "#" || first == "!" { escaped = "\\" + escaped }
        if escaped.hasSuffix(" ") { escaped = String(escaped.dropLast()) + "\\ " }
        return escaped
    }

    /// Whether some line ignores all of `.claude`, in any of the spellings git accepts.
    static func ignoresClaudeDirectory(_ contents: String) -> Bool {
        for line in contents.split(separator: "\n", omittingEmptySubsequences: false) {
            var pattern = line.trimmingCharacters(in: .whitespaces)
            guard !pattern.isEmpty, !pattern.hasPrefix("#") else { continue }
            // A negation re-includes the path, so it is not a match.
            guard !pattern.hasPrefix("!") else { continue }
            if pattern.hasPrefix("/") { pattern.removeFirst() }
            if pattern.hasSuffix("/") { pattern.removeLast() }
            if pattern == Self.claudeDirectoryName { return true }
        }
        return false
    }

    /// Whether the line older versions appended is present, in exactly that spelling.
    static func hasLegacyEntry(_ contents: String) -> Bool {
        contents.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == legacyGitignoreEntry
        }
    }

    /// Whether `.claude/` contains nothing but `skills/`, and that nothing but symlinks.
    ///
    /// Whoever wrote `.claude/` into `.gitignore` cannot be known; this is the case where
    /// dropping the line cannot expose anything but the links the block takes over.
    var claudeDirectoryHoldsOnlyLinks: Bool {
        let fileManager = FileManager.default
        let top = (try? fileManager.contentsOfDirectory(atPath: LinkManager.filesystemPath(claudeDirectory))) ?? []
        guard top.allSatisfy({ $0 == Self.skillsSubdirectory || $0 == ".DS_Store" }) else { return false }
        let entries = (try? fileManager.contentsOfDirectory(
            at: skillsDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        return entries.allSatisfy { LinkManager.isSymlink($0) || $0.lastPathComponent == ".DS_Store" }
    }

    /// `.git` is a directory in a normal clone and a file in a worktree or submodule.
    var isGitWorkingTree: Bool {
        FileManager.default.fileExists(
            atPath: projectRoot.appending(path: ".git", directoryHint: .notDirectory)
                .path(percentEncoded: false)
        )
    }
}
