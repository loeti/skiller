import Foundation

/// Read-only check of a project against its `.agents/skills.json`.
///
/// The project-side counterpart of `WorkspaceDoctor`, and like it, it never repairs anything.
/// Its main job is the one only a hash can do: noticing that a vendored copy was edited, which
/// a later `apply --vendor` would otherwise have to refuse without anyone knowing why.
public enum ProjectDoctor {
    public typealias Issue = WorkspaceDoctor.Issue

    /// Issues in the project, with paths relative to its root. Empty when there is no manifest.
    ///
    /// A manifest that does not parse is an issue like any other rather than an error: doctor
    /// exists to report what is wrong, and throwing would also skip the workspace checks.
    public static func diagnose(projectRoot: URL) -> [Issue] {
        let applier = ProjectApplier(projectRoot: projectRoot, installsDirectory: projectRoot)
        let manifest: ProjectManifest
        do {
            guard let read = try ProjectManifest.read(from: applier.manifestFile) else { return [] }
            manifest = read
        } catch {
            let reason = (error as? ProjectManifest.ReadError)?.reason ?? "\(error)"
            return [Issue(
                kind: .manifestUnreadable,
                path: "\(ProjectApplier.agentsDirectoryName)/\(ProjectApplier.manifestFileName)",
                detail: "cannot be read as skiller's manifest: \(reason)",
                fix: "fix the JSON by hand; if another tool owns this file, skiller cannot share skills through it",
                isRepairableBySync: false
            )]
        }
        var issues: [Issue] = []

        for (name, entry) in manifest.skills.sorted(by: { $0.key < $1.key }) {
            let link = applier.link(for: name)
            let linkPath = "\(ProjectApplier.claudeDirectoryName)/\(ProjectApplier.skillsSubdirectory)/\(name)"
            let directory = applier.agentSkillDirectory(for: name)
            let directoryPath = "\(ProjectApplier.agentsDirectoryName)/\(ProjectApplier.skillsSubdirectory)/\(name)"

            switch entry.mode {
            case .vendor, .local:
                guard Workspace.isDirectory(directory) else {
                    issues.append(Issue(
                        kind: entry.mode == .vendor ? .vendorMissing : .localSkillMissing,
                        path: directoryPath,
                        detail: "the manifest lists '\(name)' as \(entry.mode.rawValue), but its directory is gone",
                        fix: entry.mode == .vendor
                            ? "skiller apply --vendor <group>, or drop '\(name)' from .agents/skills.json"
                            : "restore it from git, or drop '\(name)' from .agents/skills.json",
                        isRepairableBySync: false
                    ))
                    continue
                }
                if entry.mode == .vendor, let recorded = entry.hash,
                   let actual = try? SkillSnapshot.hash(of: directory), actual != recorded {
                    issues.append(Issue(
                        kind: .vendorModified,
                        path: directoryPath,
                        detail: "the vendored copy no longer matches the hash recorded when it was copied",
                        fix: "keep the edits by changing its mode to \"local\", or delete the directory and re-run skiller apply --vendor",
                        isRepairableBySync: false
                    ))
                }
                if LinkManager.state(of: link, expectedTarget: directory, style: .relative) != .correct {
                    issues.append(Issue(
                        kind: .projectLinkMissing,
                        path: linkPath,
                        detail: "should be a relative link to \(directoryPath)",
                        fix: "skiller install",
                        isRepairableBySync: false
                    ))
                }
            case .link:
                // Where it points depends on the machine; only whether it resolves is checkable.
                let resolves = LinkManager.isSymlink(link)
                    && FileManager.default.fileExists(atPath: link.path(percentEncoded: false))
                if !resolves {
                    issues.append(Issue(
                        kind: .projectLinkMissing,
                        path: linkPath,
                        detail: "'\(name)' is pinned in the manifest but not linked on this machine",
                        fix: "skiller install, or \(ProjectApplier.installScriptPath) without skiller",
                        isRepairableBySync: false
                    ))
                }
            }
        }
        return issues
    }
}
