import ArgumentParser
import Foundation
import SkillerKit

struct InstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Restore a project's skills from .agents/skills.json.",
        discussion: """
            For a project that recorded its skills with `apply --pin` or `apply --vendor`. \
            Pinned skills missing from your workspace are added at the pinned commit and \
            linked into .claude/skills/; vendored and project-owned skills in .agents/skills/ \
            get their links checked.

            A workspace clone shared with other skills is not moved to a project's pin unless \
            --checkout is given, because other projects use it too.
            """
    )

    @Option(name: .long, help: "Project directory. Defaults to the current directory.")
    var project: String?

    @Flag(name: .long, help: "Move shared clones to the pinned commit, along with every skill in them.")
    var checkout = false

    @OptionGroup var workspaceOptions: WorkspaceOptions

    func run() async throws {
        let workspace = try workspaceOptions.resolve()
        let projectRoot = URL(
            filePath: project ?? FileManager.default.currentDirectoryPath,
            directoryHint: .isDirectory
        ).standardizedFileURL

        var installer = ProjectInstaller(projectRoot: projectRoot, installer: SkillInstaller(workspace: workspace))
        let reporter = ProgressReporter()
        let report = try await installer.install(checkoutPinned: checkout, onProgress: { reporter.report($0) })
        reporter.finish()

        for name in report.installed { print("added    \(name) to the workspace") }
        for name in report.linked { print("link     .claude/skills/\(name)") }
        for line in report.drift { print("drift    \(line)") }
        for name in report.missing { print("missing  .agents/skills/\(name) is listed in the manifest but not there") }
        for name in report.blocked { print("blocked  .claude/skills/\(name) is a real file or directory — left untouched") }
        for name in report.unregistered {
            print("note     .agents/skills/\(name) is not in the manifest — add \"\(name)\": {\"mode\": \"local\"} to link it")
        }
        for line in report.failures { print("failed   \(line)") }

        switch report.gitignore {
        case .created: print("created .gitignore with the skiller block")
        case .updated: print("updated the skiller block in .gitignore")
        default: break
        }

        let total = report.linked.count + report.unchanged.count
        print("")
        print("\(total) skill(s) linked, \(report.unchanged.count) already in place.")
        if !report.failures.isEmpty || !report.missing.isEmpty {
            throw ExitCode.failure
        }
    }
}
