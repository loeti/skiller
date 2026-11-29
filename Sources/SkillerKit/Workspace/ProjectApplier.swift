import Foundation

/// Materialises a resolved set of skills in a project's `.claude/skills/`.
///
/// By default the workspace stays the single copy of every skill and a project only gets
/// absolute links into it — see `LinkManager.LinkStyle`. Those links work on this machine
/// only, so two further modes record the skills in a checked-in manifest for everyone else
/// (`ProjectManifest`): `pin` records source and commit, `vendor` copies the content in.
///
/// Reads the lock but never changes workspace state.
public struct ProjectApplier: Sendable {
    public static let claudeDirectoryName = ".claude"
    public static let skillsSubdirectory = "skills"
    public static let agentsDirectoryName = ".agents"
    public static let manifestFileName = "skills.json"
    public static let installScriptPath = "scripts/install-skills.sh"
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

    /// `.agents/skills/` — vendored copies and the project's own skills, both checked in.
    public var agentSkillsDirectory: URL {
        projectRoot
            .appending(path: Self.agentsDirectoryName, directoryHint: .isDirectory)
            .appending(path: Self.skillsSubdirectory, directoryHint: .isDirectory)
    }

    public var manifestFile: URL {
        projectRoot
            .appending(path: Self.agentsDirectoryName, directoryHint: .isDirectory)
            .appending(path: Self.manifestFileName, directoryHint: .notDirectory)
    }

    public var installScript: URL {
        projectRoot.appending(path: Self.installScriptPath, directoryHint: .notDirectory)
    }

    public func link(for name: String) -> URL {
        skillsDirectory.appending(path: name, directoryHint: .notDirectory)
    }

    /// `.agents/skills/<name>`, where a vendored or project-owned skill lives.
    public func agentSkillDirectory(for name: String) -> URL {
        agentSkillsDirectory.appending(path: name, directoryHint: .notDirectory)
    }

    // MARK: - Report

    /// How `apply` materialises the skills.
    public enum Mode: Sendable, Equatable {
        /// Absolute links into the workspace, ignored by git. Nothing is recorded.
        case link
        /// Like `link`, and the source and commit are recorded in the manifest.
        case pin
        /// A checked-in copy in `.agents/skills/`, reached through a relative link.
        case vendor
    }

    public enum ApplyError: Error, CustomStringConvertible, Equatable {
        case unclearLicence([String])
        case notPinnable([String])
        case noCommitRecorded([String])
        case unrecordableSource([String])

        public var description: String {
            switch self {
            case .unclearLicence(let names):
                """
                Not vendoring \(names.joined(separator: ", ")): the licence is unclear (⚠ licence?). \
                Vendoring redistributes a skill inside this repository, which its licence has to \
                allow. Check with `skiller info <name>`, then re-run with --allow-unknown-licence \
                if you are sure. Nothing was changed.
                """
            case .notPinnable(let names):
                """
                Cannot pin \(names.joined(separator: ", ")): there is no repository to fetch it from \
                (adopted from a local directory, or not in the lock file). Use --vendor to check \
                the content in instead. Nothing was changed.
                """
            case .noCommitRecorded(let names):
                """
                Cannot pin \(names.joined(separator: ", ")): the lock file records no commit for \
                it, so there is nothing to pin to. `skiller sync` records the current one. \
                Nothing was changed.
                """
            case .unrecordableSource(let names):
                """
                Cannot record \(names.joined(separator: ", ")) in the manifest: a path component \
                is empty, '.', '..', starts with '-', or uses characters other than letters, \
                digits and '._-@+'. Nothing was changed.
                """
            }
        }
    }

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
        /// Skills whose content was copied into `.agents/skills/` by this run.
        public var vendored: [String] = []
        /// Vendored copies edited since they were made. Never overwritten.
        public var modified: [String] = []
        /// `name/path` of symlinks inside a skill that point outside it, left out of its copy.
        public var skippedLinks: [String] = []
        /// Skills the manifest says are vendored or the project's own, which this mode does
        /// not touch.
        public var keptByManifest: [String] = []
        /// Why `.agents/skills.json` could not be read, when a plain link run went ahead without
        /// it. The file is left untouched.
        public var unreadableManifest: String?
        public var manifestUpdated = false
        public var installScriptWritten = false
        public var gitignore: GitignoreOutcome = .disabled
        public var legacyGitignoreEntry: LegacyGitignoreEntry = .none

        public var madeChanges: Bool {
            !created.isEmpty || !updated.isEmpty || !removed.isEmpty || !vendored.isEmpty
                || manifestUpdated || installScriptWritten
                || gitignore == .updated || gitignore == .created
        }
    }

    // MARK: - Apply

    /// - Parameter mode: see `Mode`.
    /// - Parameter lock: where each skill came from; `pin` and `vendor` record it.
    /// - Parameter allowUnknownLicence: vendor skills whose licence needs review anyway.
    /// - Parameter clean: remove the existing symlinks in `.claude/skills/` first, except the
    ///   checked-in ones the manifest records. Real files and directories are never removed,
    ///   with or without this flag — `LinkManager` refuses.
    /// - Parameter dryRun: compute the same report without touching the filesystem.
    public func apply(
        _ skills: [ResolvedSkill],
        mode: Mode = .link,
        lock: LockFile = LockFile(),
        allowUnknownLicence: Bool = false,
        clean: Bool = false,
        dryRun: Bool = false,
        updateGitignore: Bool = true
    ) throws -> Report {
        var report = Report()
        let applied = Set(skills.map(\.name))
        let manifestBefore: ProjectManifest?
        do {
            manifestBefore = try ProjectManifest.read(from: manifestFile)
        } catch let error as ProjectManifest.ReadError where mode == .link {
            // Plain links never write the manifest, so a file this tool cannot read — another
            // tool's, or a broken one — need not stop them. `pin` and `vendor` still refuse.
            report.unreadableManifest = error.reason
            manifestBefore = nil
        }
        var manifest = manifestBefore ?? ProjectManifest()

        // Checked in on purpose. Another mode must not turn them back into machine-local links.
        // Without a readable manifest, a link into `.agents/skills/` is the only sign of that.
        let checkedInLinks = report.unreadableManifest == nil
            ? Set(manifest.names(.local) + manifest.names(.vendor))
            : Set(linksIntoAgentSkills())
        let protected = report.unreadableManifest == nil
            ? Set(manifest.names(.local) + (mode == .vendor ? [] : manifest.names(.vendor)))
            : checkedInLinks
        let toApply = skills.filter { !protected.contains($0.name) }
        report.keptByManifest = skills.map(\.name).filter { protected.contains($0) }

        // Refuse before changing anything, so a refused apply leaves no half-done state.
        try checkPreconditions(toApply, mode: mode, lock: lock, allowUnknownLicence: allowUnknownLicence)

        // Snapshot before anything changes, so `stale` describes what was there on arrival.
        let existingLinks = LinkManager.symlinks(in: skillsDirectory)

        var cleared: Set<String> = []
        if clean {
            for link in existingLinks where !checkedInLinks.contains(link.lastPathComponent) {
                let name = link.lastPathComponent
                if !dryRun { try LinkManager.removeLink(at: link) }
                cleared.insert(name)
                // A link that is about to be recreated is not a removal worth reporting; it
                // shows up below as created or unchanged.
                if !applied.contains(name) {
                    report.removed.append(name)
                    // The project no longer uses it, so other machines should not restore it.
                    if manifest[name]?.mode == .link { manifest[name] = nil }
                }
            }
        }

        if !dryRun {
            try FileManager.default.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
        }

        /// Names that end up as machine-local links, for `.gitignore`.
        var machineLocal: [String] = []
        for skill in toApply {
            switch mode {
            case .link, .pin:
                guard try applyLink(skill, cleared: cleared.contains(skill.name), dryRun: dryRun, report: &report)
                else { continue }
                machineLocal.append(skill.name)
                if mode == .pin, let locked = lock[skill.name] {
                    manifest[skill.name] = ProjectManifest.Entry(
                        mode: .link,
                        source: ProjectManifest.source(for: locked),
                        ref: locked.gitRef,
                        commit: locked.commit,
                        license: locked.license
                    )
                }
            case .vendor:
                try applyVendored(
                    skill,
                    locked: lock[skill.name],
                    manifest: &manifest,
                    cleared: cleared.contains(skill.name),
                    dryRun: dryRun,
                    report: &report
                )
            }
        }

        if !clean {
            for link in existingLinks where !applied.contains(link.lastPathComponent) {
                guard isManaged(link) else { continue }
                report.stale.append(link.lastPathComponent)
            }
        }

        if report.unreadableManifest == nil, manifest != (manifestBefore ?? ProjectManifest()) {
            report.manifestUpdated = true
            if !dryRun { try manifest.write(to: manifestFile) }
        }
        if !manifest.names(.link).isEmpty || !manifest.names(.local).isEmpty {
            let script = Self.installScriptContents
            let current = try? String(contentsOf: installScript, encoding: .utf8)
            if current != script {
                report.installScriptWritten = true
                if !dryRun { try writeInstallScript(script) }
            }
        }

        if updateGitignore {
            // What will be a machine-local link once this run is done: our links that were
            // already there and survive, plus the ones this run leaves in place.
            let vendoredNow = Set(manifest.names(.vendor))
            let surviving = existingLinks
                .map(\.lastPathComponent)
                .filter { name in
                    isManaged(link(for: name)) && !report.removed.contains(name) && !vendoredNow.contains(name)
                }
            (report.gitignore, report.legacyGitignoreEntry) = try self.updateGitignore(
                ignoring: Set(surviving + machineLocal),
                dryRun: dryRun
            )
        }
        return report
    }

    private func checkPreconditions(
        _ skills: [ResolvedSkill],
        mode: Mode,
        lock: LockFile,
        allowUnknownLicence: Bool
    ) throws {
        switch mode {
        case .link:
            return
        case .pin:
            let unpinnable = skills.map(\.name).filter { lock[$0]?.origin != .git }
            guard unpinnable.isEmpty else { throw ApplyError.notPinnable(unpinnable.sorted()) }
            // Lock files from before commits were recorded decode with an empty one; a pin
            // without a commit is nothing another machine could restore.
            let uncommitted = skills.map(\.name).filter { lock[$0]?.commit.isEmpty ?? true }
            guard uncommitted.isEmpty else { throw ApplyError.noCommitRecorded(uncommitted.sorted()) }
            try checkRecordableSources(skills, lock: lock)
        case .vendor:
            try checkRecordableSources(skills, lock: lock)
            guard !allowUnknownLicence else { return }
            // An install the lock does not know has no recorded licence either.
            let unclear = skills.map(\.name).filter { lock[$0]?.needsLicenseReview ?? true }
            guard unclear.isEmpty else { throw ApplyError.unclearLicence(unclear.sorted()) }
        }
    }

    /// `ProjectManifest.read` validates every source, so one it would reject must not be
    /// written in the first place — the project would be locked out of its own manifest.
    private func checkRecordableSources(_ skills: [ResolvedSkill], lock: LockFile) throws {
        let unrecordable = skills.compactMap { skill -> String? in
            guard let locked = lock[skill.name], let source = ProjectManifest.source(for: locked) else { return nil }
            return ProjectManifest.isSafeSource(source) ? nil : "\(skill.name) (\(source))"
        }
        guard unrecordable.isEmpty else { throw ApplyError.unrecordableSource(unrecordable.sorted()) }
    }

    /// Links a skill into the workspace. Returns whether a link is in place afterwards.
    private func applyLink(
        _ skill: ResolvedSkill,
        cleared: Bool,
        dryRun: Bool,
        report: inout Report
    ) throws -> Bool {
        let link = link(for: skill.name)
        var state = LinkManager.state(of: link, expectedTarget: skill.installPath, style: .absolute)
        // A dry run leaves the links in place, so `--clean` has to be simulated for the report
        // to match what a real run would print.
        if cleared && dryRun { state = .missing }

        switch state {
        case .correct:
            report.unchanged.append(skill.name)
            return true
        case .missing:
            report.created.append(skill.name)
        case .wrongTarget, .broken:
            report.updated.append(skill.name)
        case .occupiedByRealPath:
            report.blocked.append(skill.name)
            return false
        }

        if !dryRun {
            try LinkManager.createLink(at: link, to: skill.installPath, replaceExisting: true, style: .absolute)
        }
        return true
    }

    /// Copies a skill into `.agents/skills/<name>/` and links it with a relative link, which,
    /// unlike a link into the workspace, is valid in every clone of the project.
    private func applyVendored(
        _ skill: ResolvedSkill,
        locked: LockedSkill?,
        manifest: inout ProjectManifest,
        cleared: Bool,
        dryRun: Bool,
        report: inout Report
    ) throws {
        let link = link(for: skill.name)
        let copy = agentSkillDirectory(for: skill.name)
        let recorded = manifest[skill.name]

        var state = LinkManager.state(of: link, expectedTarget: copy, style: .relative)
        if cleared && dryRun { state = .missing }
        if state == .occupiedByRealPath {
            report.blocked.append(skill.name)
            return
        }

        let sourceHash = try SkillSnapshot.hash(of: skill.installPath)
        var needsCopy = true
        if FileManager.default.fileExists(atPath: LinkManager.filesystemPath(copy)) {
            // Only a copy this manifest made may be replaced; anything else is the project's.
            guard recorded?.mode == .vendor else {
                report.blocked.append(skill.name)
                return
            }
            let current = try SkillSnapshot.hash(of: copy)
            guard current == recorded?.hash else {
                report.modified.append(skill.name)
                return
            }
            needsCopy = current != sourceHash
        }

        if needsCopy {
            report.vendored.append(skill.name)
            report.skippedLinks += SkillSnapshot.files(in: skill.installPath).escapingLinks
                .map { "\(skill.name)/\($0)" }
            if !dryRun {
                try FileManager.default.createDirectory(at: agentSkillsDirectory, withIntermediateDirectories: true)
                try SkillSnapshot.copy(from: skill.installPath, to: copy)
            }
        }

        switch state {
        case .correct:
            report.unchanged.append(skill.name)
        case .missing:
            report.created.append(skill.name)
        case .wrongTarget, .broken:
            report.updated.append(skill.name)
        case .occupiedByRealPath:
            return
        }
        if !dryRun {
            try LinkManager.createLink(at: link, to: copy, replaceExisting: true, style: .relative)
        }

        let commit = locked.flatMap { $0.origin == .git && !$0.commit.isEmpty ? $0.commit : nil }
        manifest[skill.name] = ProjectManifest.Entry(
            mode: .vendor,
            source: locked.flatMap(ProjectManifest.source(for:)),
            ref: locked?.gitRef,
            commit: commit,
            hash: sourceHash,
            license: locked?.license
        )
    }

    /// Names of links in `.claude/skills/` that point into `.agents/skills/`.
    private func linksIntoAgentSkills() -> [String] {
        LinkManager.symlinks(in: skillsDirectory).compactMap { link in
            guard let destination = LinkManager.resolvedDestination(of: link),
                  LinkManager.samePath(destination.deletingLastPathComponent(), agentSkillsDirectory)
            else { return nil }
            return link.lastPathComponent
        }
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
        var lines = gitignoreLines(contents)
        // A trailing newline shows up as one empty last element; it is put back at the end.
        if lines.last == "" { lines.removeLast() }
        let originalLines = lines
        // Lines keep their '\r' in a CRLF file; the block is written in the file's own style
        // so that comparing against the original stays exact.
        let lineEnd = contents.contains("\r\n") ? "\r" : ""

        var insertionIndex: Int?
        if let start = lines.firstIndex(where: { trimmed($0) == gitignoreBlockStart }) {
            let end = lines[start...].firstIndex { trimmed($0) == gitignoreBlockEnd }
            lines.removeSubrange(start...(end ?? start))
            insertionIndex = start
        }

        if dropLegacyEntry {
            for index in lines.indices.reversed() where trimmed(lines[index]) == legacyGitignoreEntry {
                lines.remove(at: index)
                if let insertion = insertionIndex, index < insertion { insertionIndex = insertion - 1 }
            }
        }

        if !names.isEmpty {
            let block = [gitignoreBlockStart]
                + names.sorted().map { "\(claudeDirectoryName)/\(skillsSubdirectory)/\(gitignoreEscaped($0))" }
                + [gitignoreBlockEnd]
            lines.insert(contentsOf: block.map { $0 + lineEnd }, at: insertionIndex ?? lines.count)
        }

        // Untouched content comes back byte for byte, missing final newline included, so that
        // an unchanged block never reads as an update.
        guard lines != originalLines else { return contents }
        // Every line but an unterminated last one already carries its '\r'.
        if !lineEnd.isEmpty { lines = lines.map { $0.hasSuffix(lineEnd) ? $0 : $0 + lineEnd } }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// The lines of a `.gitignore`, each keeping the '\r' of a CRLF file. Not `split`: to Swift,
    /// "\r\n" is one Character, so splitting on "\n" would leave a CRLF file in one piece.
    private static func gitignoreLines(_ contents: String) -> [String] {
        contents.components(separatedBy: "\n")
    }

    /// A `.gitignore` line without surrounding blanks, including the '\r' of a CRLF file.
    private static func trimmed(_ line: some StringProtocol) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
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
        for line in gitignoreLines(contents) {
            var pattern = trimmed(line)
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
        gitignoreLines(contents).contains {
            trimmed($0) == legacyGitignoreEntry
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
