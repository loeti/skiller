import Foundation

/// Restores a project's skills from its manifest, the way `npm ci` restores from a lockfile.
///
/// The counterpart of `apply --pin` / `--vendor` on another machine: pinned skills are added to
/// this machine's workspace if they are missing and linked, vendored and project-owned skills
/// only get their links checked. Workspace changes go through `SkillInstaller` as everywhere
/// else; this type only decides what to ask it for.
public struct ProjectInstaller: Sendable {
    public private(set) var installer: SkillInstaller
    public let applier: ProjectApplier

    public init(projectRoot: URL, installer: SkillInstaller) {
        self.installer = installer
        self.applier = ProjectApplier(projectRoot: projectRoot, workspace: installer.workspace)
    }

    public enum InstallError: Error, CustomStringConvertible {
        case noManifest(String)

        public var description: String {
            switch self {
            case .noManifest(let path):
                "No manifest at \(path). `skiller apply --pin <group>` or `--vendor <group>` creates one."
            }
        }
    }

    public struct Report: Sendable {
        /// Pinned skills this run added to the workspace.
        public var installed: [String] = []
        public var linked: [String] = []
        public var unchanged: [String] = []
        /// `name: workspace <sha>, project pins <sha>` — the link works, but not at the pin.
        public var drift: [String] = []
        /// Vendored or project-owned skills whose content is not in `.agents/skills/`.
        public var missing: [String] = []
        /// Skill directories in `.agents/skills/` the manifest does not mention.
        public var unregistered: [String] = []
        public var blocked: [String] = []
        public var failures: [String] = []
        public var gitignore: ProjectApplier.GitignoreOutcome = .disabled
    }

    /// - Parameter checkoutPinned: move a shared clone to the pinned commit even though other
    ///   skills from that repository move with it. Without it, a differing commit is only
    ///   reported, since the workspace serves other projects too.
    public mutating func install(
        checkoutPinned: Bool = false,
        onProgress: (@Sendable (SkillInstaller.Progress) -> Void)? = nil
    ) async throws -> Report {
        guard let manifest = try ProjectManifest.read(from: applier.manifestFile) else {
            throw InstallError.noManifest(applier.manifestFile.path(percentEncoded: false))
        }
        var report = Report()
        try FileManager.default.createDirectory(at: applier.skillsDirectory, withIntermediateDirectories: true)

        for (name, entry) in manifest.skills.sorted(by: { $0.key < $1.key }) {
            do {
                switch entry.mode {
                case .link:
                    try await restorePinned(
                        name: name,
                        entry: entry,
                        checkoutPinned: checkoutPinned,
                        onProgress: onProgress,
                        report: &report
                    )
                case .vendor, .local:
                    let directory = applier.agentSkillDirectory(for: name)
                    guard Workspace.isDirectory(directory) else {
                        report.missing.append(name)
                        continue
                    }
                    link(name, to: directory, style: .relative, report: &report)
                }
            } catch {
                report.failures.append("\(name): \(error)")
            }
        }

        report.unregistered = unregisteredSkills(in: manifest)

        let machineLocal = LinkManager.symlinks(in: applier.skillsDirectory)
            .filter(applier.isManaged)
            .map(\.lastPathComponent)
        report.gitignore = try applier.updateGitignore(ignoring: Set(machineLocal), dryRun: false).0
        return report
    }

    private mutating func restorePinned(
        name: String,
        entry: ProjectManifest.Entry,
        checkoutPinned: Bool,
        onProgress: (@Sendable (SkillInstaller.Progress) -> Void)?,
        report: inout Report
    ) async throws {
        guard let ref = entry.skillRef else {
            report.failures.append("\(name): no usable \"source\" in the manifest")
            return
        }
        let pinned = entry.commit ?? ""

        if let locked = installer.workspace.lock[name] {
            guard locked.matches(ref) else {
                report.failures.append(
                    "\(name): installs/\(name) in this workspace is \(locked.sourceDescription), "
                        + "the project wants \(ref.canonical). Remove or rename the workspace's copy first."
                )
                return
            }
        } else {
            do {
                _ = try await installer.install(ref: ref, as: name, onProgress: onProgress)
            } catch where !pinned.isEmpty {
                // Resolved at the tip, a skill that was moved or deleted upstream since it was
                // pinned is not found — but the pinned commit still has it. If that fails too,
                // its error is the one that says why the pin cannot be restored.
                _ = try await installer.install(
                    ref: ref,
                    as: name,
                    atCommit: pinned,
                    moveSharedClone: checkoutPinned,
                    onProgress: onProgress
                )
            }
            report.installed.append(name)
        }

        if let current = installer.workspace.lock[name]?.commit, !pinned.isEmpty, current != pinned {
            // A clone only this skill uses can follow the pin freely. A shared one serves other
            // skills, and through them other projects, so it moves only when asked to.
            let sharers = installer.workspace.lock.skills.filter {
                $0.origin == .git && $0.cloneKey == installer.workspace.lock[name]?.cloneKey
            }
            if sharers.count == 1 || checkoutPinned {
                try await installer.checkout(name: name, commit: pinned)
            } else {
                report.drift.append(
                    "\(name): workspace at \(current.prefix(7)), project pins \(pinned.prefix(7)) — "
                        + "the clone is shared with \(sharers.map(\.name).filter { $0 != name }.joined(separator: ", ")); "
                        + "re-run with --checkout to move them all"
                )
            }
        }

        link(name, to: installer.workspace.layout.installLink(name: name), style: .absolute, report: &report)
    }

    private func link(_ name: String, to target: URL, style: LinkManager.LinkStyle, report: inout Report) {
        let link = applier.link(for: name)
        switch LinkManager.state(of: link, expectedTarget: target, style: style) {
        case .correct:
            report.unchanged.append(name)
        case .occupiedByRealPath:
            report.blocked.append(name)
        case .missing, .wrongTarget, .broken:
            do {
                try LinkManager.createLink(at: link, to: target, replaceExisting: true, style: style)
                report.linked.append(name)
            } catch {
                report.failures.append("\(name): \(error)")
            }
        }
    }

    /// Directories in `.agents/skills/` holding a `SKILL.md` that no manifest entry claims.
    private func unregisteredSkills(in manifest: ProjectManifest) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: LinkManager.filesystemPath(applier.agentSkillsDirectory)
        )) ?? []
        return names.filter { name in
            guard !name.hasPrefix("."), manifest[name] == nil else { return false }
            let skillFile = applier.agentSkillDirectory(for: name)
                .appending(path: SkillManifest.fileName, directoryHint: .notDirectory)
            return FileManager.default.fileExists(atPath: skillFile.path(percentEncoded: false))
        }.sorted()
    }
}
