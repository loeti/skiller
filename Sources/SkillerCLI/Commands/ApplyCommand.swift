import ArgumentParser
import Foundation
import SkillerKit

struct ApplyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apply",
        abstract: "Flatten groups into the current project's .claude/skills/.",
        discussion: """
            Every requested group is resolved down to the skills it references, following \
            subgroups as deep as they go. The result is a flat set of links in \
            .claude/skills/ — the intermediate group levels do not appear.

            A skill reachable through more than one group is linked once. Links point at \
            installs/ in the workspace, so `skiller sync --update` reaches applied projects \
            without re-running apply.

            Links are left alone unless they are ours: anything else in .claude/skills/ \
            survives, and --clean only ever removes symlinks, never real directories.

            The links are listed in a block in .gitignore between '# >>> skiller' and \
            '# <<< skiller'. apply rewrites that block and nothing else, so the rest of \
            .claude/ can still be versioned.

            Those links only work on this machine. To share skills with a team, record them \
            in the checked-in manifest .agents/skills.json:

              --pin     records source and commit. Others run `skiller install`, or the \
                        generated scripts/install-skills.sh without skiller.
              --vendor  copies the skill into .agents/skills/<name>/ and links it relatively. \
                        Works after git clone with no tool at all. Skills with an unclear \
                        licence are refused unless --allow-unknown-licence is given.
            """
    )

    @Argument(help: "Groups to apply, e.g. ios vpbank.")
    var groups: [String]

    @Flag(name: [.customLong("dry-run"), .customShort("n")], help: "Report what would happen, change nothing.")
    var dryRun = false

    @Flag(name: .shortAndLong, help: "Remove the existing symlinks in .claude/skills/ first.")
    var clean = false

    @Option(
        name: .long,
        help: "Project directory to apply into. Defaults to the current directory."
    )
    var project: String?

    @Flag(name: .long, help: "Leave .gitignore alone.")
    var noGitignore = false

    @Flag(name: .long, help: "Copy the skills into .agents/skills/ and record them in .agents/skills.json.")
    var vendor = false

    @Flag(name: .long, help: "Link as usual and record source and commit in .agents/skills.json.")
    var pin = false

    @Flag(name: .customLong("allow-unknown-licence"), help: "Vendor skills even if their licence is unclear.")
    var allowUnknownLicence = false

    func validate() throws {
        if vendor && pin {
            throw ValidationError("--vendor and --pin are alternatives; pick one.")
        }
        if allowUnknownLicence && !vendor {
            throw ValidationError("--allow-unknown-licence only applies to --vendor.")
        }
    }

    @OptionGroup var workspaceOptions: WorkspaceOptions

    func run() async throws {
        let workspace = try workspaceOptions.resolve()
        let projectRoot = URL(
            filePath: project ?? FileManager.default.currentDirectoryPath,
            directoryHint: .isDirectory
        ).standardizedFileURL

        guard Workspace.isDirectory(projectRoot) else {
            throw CLIError.message("'\(projectRoot.path(percentEncoded: false))' is not a directory.")
        }
        // Applying a workspace into itself would put links to installs/ under skills/, which
        // is exactly the shape `adopt` and `doctor` treat as a mistake.
        guard projectRoot != workspace.root else {
            throw CLIError.message(
                "The project directory is the workspace itself. Run apply from the project you want the skills in."
            )
        }

        let resolution = try GroupResolver.resolve(groups: groups, in: workspace)
        report(resolution)

        guard !resolution.skills.isEmpty || clean else {
            print("Nothing to apply — \(groups.joined(separator: ", ")) resolves to no skills.")
            return
        }

        let applier = ProjectApplier(projectRoot: projectRoot, workspace: workspace)
        let outcome = try applier.apply(
            resolution.skills,
            mode: vendor ? .vendor : pin ? .pin : .link,
            lock: workspace.lock,
            allowUnknownLicence: allowUnknownLicence,
            clean: clean,
            dryRun: dryRun,
            updateGitignore: !noGitignore
        )
        printOutcome(outcome, applier: applier, resolution: resolution)
    }

    /// Problems found while walking the groups. They never stop the apply — a dangling link in
    /// one corner of a group tree should not withhold the rest of it.
    private func report(_ resolution: GroupResolver.Resolution) {
        for cycle in resolution.cycles {
            print("cycle    \(cycle) — traversal stopped there")
        }
        for path in resolution.deadLinks {
            print("dead     \(path) resolves to nothing")
        }
        for path in resolution.unadopted {
            print("skipped  \(path) is a real directory — run `skiller adopt \(path)`")
        }
        for collision in resolution.collisions {
            print("clash    \(collision)")
        }
        if resolution.hasProblems { print("") }
    }

    private func printOutcome(
        _ outcome: ProjectApplier.Report,
        applier: ProjectApplier,
        resolution: GroupResolver.Resolution
    ) {
        let target = LinkManager.relativePath(from: applier.projectRoot, to: applier.skillsDirectory)
        let sourceGroup = Dictionary(
            resolution.skills.map { ($0.name, $0.sourceGroup) },
            uniquingKeysWith: { first, _ in first }
        )

        if let reason = outcome.unreadableManifest {
            print(
                "warning: .agents/skills.json cannot be read (\(reason)) — linking without it and "
                    + "leaving it untouched. --pin and --vendor need it fixed first."
            )
        }
        for name in outcome.created.sorted() {
            print("link     \(target)/\(name)  ← \(sourceGroup[name] ?? "")")
        }
        for name in outcome.updated.sorted() {
            print("relink   \(target)/\(name)  ← \(sourceGroup[name] ?? "")")
        }
        for name in outcome.removed.sorted() {
            print("remove   \(target)/\(name)")
        }
        for name in outcome.vendored.sorted() {
            print("copy     .agents/skills/\(name)")
        }
        for name in outcome.blocked.sorted() {
            print("blocked  \(target)/\(name) or .agents/skills/\(name) is not ours — left untouched")
        }
        for path in outcome.skippedLinks.sorted() {
            print("skipped  \(path) links outside the skill — not copied")
        }
        for name in outcome.modified.sorted() {
            print("modified .agents/skills/\(name) was edited since it was vendored — left untouched")
        }
        for name in outcome.keptByManifest.sorted() {
            print("kept     \(name) is checked in according to .agents/skills.json — left as it is")
        }

        print("")
        let verb = dryRun ? "would be applied" : "applied"
        print("\(resolution.skills.count) skill(s) \(verb) to \(target)/ from \(groups.joined(separator: ", ")).")
        if !outcome.unchanged.isEmpty {
            print("\(outcome.unchanged.count) already up to date.")
        }

        if !outcome.stale.isEmpty {
            print(
                "\(outcome.stale.count) link(s) from an earlier apply are not in these groups: "
                    + "\(outcome.stale.sorted().joined(separator: ", ")). Re-run with --clean to drop them."
            )
        }

        let would = dryRun ? "would " : ""
        if outcome.manifestUpdated {
            print("\(would)\(dryRun ? "update" : "updated") .agents/skills.json")
        }
        if outcome.installScriptWritten {
            print("\(would)\(dryRun ? "write" : "wrote") \(ProjectApplier.installScriptPath)")
        }
        switch outcome.gitignore {
        case .created:
            print("\(dryRun ? "would create" : "created") .gitignore with the skiller block")
        case .updated:
            print("\(dryRun ? "would update" : "updated") the skiller block in .gitignore")
        case .skippedNoRepository:
            print("no .gitignore and no git repository here — left alone")
        case .unchanged, .disabled:
            break
        }
        switch outcome.legacyGitignoreEntry {
        case .migrated:
            print("\(would)\(dryRun ? "replace" : "replaced") '.claude/' in .gitignore — only the links are ignored now")
        case .kept:
            print(
                "note: a line in .gitignore still ignores all of .claude/. Remove it if an older "
                    + "skiller added it and you want to version the rest of .claude/."
            )
        case .none:
            break
        }

        if dryRun && outcome.madeChanges {
            print("")
            print("Dry run — nothing was written.")
        }
    }
}
