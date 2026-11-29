import Foundation
import Testing

@testable import SkillerKit

@Suite("Sharing a project's skills through .agents/skills.json")
struct ProjectManifestTests {
    typealias Fixture = GroupResolverTests.Fixture

    /// An install in group `group`, recorded in the lock with the given licence.
    static func prepare(_ fixture: Fixture, _ names: [String], license: String? = "MIT", origin: SkillOrigin = .git) throws -> LockFile {
        var workspace = fixture.workspace
        for name in names {
            try fixture.install(name)
            try fixture.link(name, into: "group")
            try workspace.updateLock {
                $0.upsert(LockedSkill(
                    name: name,
                    origin: origin,
                    host: origin == .git ? "github.com" : "",
                    owner: origin == .git ? "owner" : "",
                    repo: origin == .git ? "repo" : "",
                    skillPath: origin == .git ? "skills/\(name)" : "",
                    commit: origin == .git ? "a1b2c3d4" : "",
                    license: license
                ))
            }
        }
        return workspace.lock
    }

    static func skills(_ fixture: Fixture) throws -> [ResolvedSkill] {
        try GroupResolver.resolve(groups: ["group"], in: fixture.workspace).skills
    }

    static func gitRepository(_ project: URL) throws {
        try FileManager.default.createDirectory(
            at: project.appending(path: ".git", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
    }

    // MARK: - Vendor

    @Test("vendoring copies the skill in, links it relatively and records it")
    func vendorCopiesAndRecords() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["swiftui-expert"])
        let project = try fixture.project()
        try Self.gitRepository(project)
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)

        let report = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)

        #expect(report.vendored == ["swiftui-expert"])
        let copy = applier.agentSkillDirectory(for: "swiftui-expert")
        #expect(!LinkManager.isSymlink(copy))
        #expect(FileManager.default.fileExists(atPath: copy.appending(path: "SKILL.md").path(percentEncoded: false)))
        let destination = try FileManager.default.destinationOfSymbolicLink(
            atPath: applier.link(for: "swiftui-expert").path(percentEncoded: false)
        )
        #expect(destination == "../../.agents/skills/swiftui-expert")

        let entry = try #require(try ProjectManifest.read(from: applier.manifestFile)?["swiftui-expert"])
        #expect(entry.mode == .vendor)
        #expect(entry.source == "github.com/owner/repo/skills/swiftui-expert")
        #expect(entry.commit == "a1b2c3d4")
        #expect(entry.license == "MIT")
        #expect(entry.hash == (try SkillSnapshot.hash(of: copy)))
        // A checked-in link must not be ignored.
        let gitignore = (try? String(contentsOf: applier.gitignoreFile, encoding: .utf8)) ?? ""
        #expect(!gitignore.contains("swiftui-expert"))
    }

    @Test("a symlink leaving the skill is not followed into the copy")
    func vendorSkipsEscapingLinks() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let secret = fixture.root.appending(path: "secret", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        try "private\n".write(to: secret.appending(path: "id_rsa"), atomically: true, encoding: .utf8)
        let install = fixture.workspace.layout.installLink(name: "skill")
        try FileManager.default.createSymbolicLink(
            atPath: install.appending(path: "keys").path(percentEncoded: false),
            withDestinationPath: secret.path(percentEncoded: false)
        )
        // A link that stays inside the skill is still followed.
        try "ref\n".write(to: install.appending(path: "reference.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: install.appending(path: "alias.md").path(percentEncoded: false),
            withDestinationPath: "reference.md"
        )

        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        let report = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)

        #expect(report.skippedLinks == ["skill/keys"])
        let copy = applier.agentSkillDirectory(for: "skill")
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "keys").path(percentEncoded: false)))
        #expect(try String(contentsOf: copy.appending(path: "alias.md"), encoding: .utf8) == "ref\n")
    }

    @Test("a skill with an unclear licence is not vendored without explicit consent")
    func vendorRefusesUnclearLicence() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["mystery"], license: nil)
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)

        #expect(throws: ProjectApplier.ApplyError.unclearLicence(["mystery"])) {
            try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)
        }
        #expect(!FileManager.default.fileExists(atPath: applier.manifestFile.path(percentEncoded: false)))
        #expect(!LinkManager.isSymlink(applier.link(for: "mystery")))

        let allowed = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock, allowUnknownLicence: true)
        #expect(allowed.vendored == ["mystery"])
    }

    @Test("an edited vendored copy is never overwritten, and doctor notices it")
    func vendorKeepsEditedCopy() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        _ = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)
        #expect(ProjectDoctor.diagnose(projectRoot: project).isEmpty)

        let file = applier.agentSkillDirectory(for: "skill").appending(path: "SKILL.md")
        try "edited by hand\n".write(to: file, atomically: true, encoding: .utf8)

        let again = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)
        #expect(again.modified == ["skill"])
        #expect(try String(contentsOf: file, encoding: .utf8) == "edited by hand\n")
        #expect(ProjectDoctor.diagnose(projectRoot: project).map(\.kind) == [.vendorModified])
    }

    @Test("re-vendoring picks up new upstream content and a new hash")
    func revendorRefreshes() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        _ = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)
        let firstHash = try ProjectManifest.read(from: applier.manifestFile)?["skill"]?.hash

        try "---\nname: skill\n---\nv2\n".write(
            to: fixture.workspace.layout.installLink(name: "skill").appending(path: "SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        let report = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)

        #expect(report.vendored == ["skill"])
        #expect(try ProjectManifest.read(from: applier.manifestFile)?["skill"]?.hash != firstHash)
        #expect(try String(
            contentsOf: applier.agentSkillDirectory(for: "skill").appending(path: "SKILL.md"),
            encoding: .utf8
        ).contains("v2"))
        #expect(try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock).vendored.isEmpty)
    }

    @Test("a plain apply and --clean leave vendored skills alone")
    func otherModesKeepVendored() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        _ = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)

        let plain = try applier.apply(try Self.skills(fixture), lock: lock, clean: true)
        #expect(plain.keptByManifest == ["skill"])
        #expect(plain.removed.isEmpty)
        let destination = try FileManager.default.destinationOfSymbolicLink(
            atPath: applier.link(for: "skill").path(percentEncoded: false)
        )
        #expect(destination == "../../.agents/skills/skill")
    }

    @Test("a directory in .agents/skills that the manifest does not own is not replaced")
    func vendorRespectsForeignDirectory() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        let foreign = applier.agentSkillDirectory(for: "skill")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try "mine\n".write(to: foreign.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)

        let report = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)
        #expect(report.blocked == ["skill"])
        #expect(try String(contentsOf: foreign.appending(path: "SKILL.md"), encoding: .utf8) == "mine\n")
    }

    // MARK: - Pin

    @Test("pinning links as usual, records source and commit, and writes the install script")
    func pinRecordsAndLinks() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        try Self.gitRepository(project)
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)

        let report = try applier.apply(try Self.skills(fixture), mode: .pin, lock: lock)

        #expect(report.created == ["skill"])
        #expect(report.installScriptWritten)
        let entry = try #require(try ProjectManifest.read(from: applier.manifestFile)?["skill"])
        #expect(entry == ProjectManifest.Entry(
            mode: .link,
            source: "github.com/owner/repo/skills/skill",
            commit: "a1b2c3d4",
            license: "MIT"
        ))
        #expect(entry.skillRef == SkillRef(owner: "owner", repo: "repo", skillID: "skills/skill"))
        #expect(try String(contentsOf: applier.gitignoreFile, encoding: .utf8).contains(".claude/skills/skill"))

        let permissions = try FileManager.default.attributesOfItem(
            atPath: applier.installScript.path(percentEncoded: false)
        )[.posixPermissions] as? Int
        #expect(permissions == 0o755)
        let syntax = try ProcessRunnerSyntaxCheck.check(applier.installScript)
        #expect(syntax, "install-skills.sh does not parse")
    }

    @Test("an adopted skill cannot be pinned, since nothing could fetch it")
    func pinRefusesLocalSkills() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["mine"], origin: .local)
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)

        #expect(throws: ProjectApplier.ApplyError.notPinnable(["mine"])) {
            try applier.apply(try Self.skills(fixture), mode: .pin, lock: lock)
        }
    }

    @Test("--clean drops pinned entries whose links it removes")
    func cleanDropsPins() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["keep", "drop"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        _ = try applier.apply(try Self.skills(fixture), mode: .pin, lock: lock)

        let remaining = try Self.skills(fixture).filter { $0.name == "keep" }
        _ = try applier.apply(remaining, mode: .pin, lock: lock, clean: true)
        #expect(try ProjectManifest.read(from: applier.manifestFile)?.skills.keys.sorted() == ["keep"])
    }

    @Test("a manifest that does not parse is reported, never overwritten")
    func brokenManifestIsNotOverwritten() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        try FileManager.default.createDirectory(
            at: applier.manifestFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "{ not json".write(to: applier.manifestFile, atomically: true, encoding: .utf8)

        #expect(throws: ProjectManifest.ReadError.self) {
            try applier.apply(try Self.skills(fixture), mode: .pin, lock: lock)
        }
        #expect(try String(contentsOf: applier.manifestFile, encoding: .utf8) == "{ not json")
    }

    @Test("a manifest whose entries could escape the project is refused as a whole")
    func rejectsEscapingEntries() throws {
        let fixture = try Fixture()
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        let hostile: [ProjectManifest] = [
            ProjectManifest(skills: ["../../outside": .init(mode: .local)]),
            ProjectManifest(skills: ["a/b": .init(mode: .local)]),
            ProjectManifest(skills: ["-rf": .init(mode: .local)]),
            ProjectManifest(skills: ["s": .init(mode: .link, source: "github.com/o/r/s", commit: "--upload-pack=x")]),
            ProjectManifest(skills: ["s": .init(mode: .link, source: "github.com/../../etc", commit: "a1b2c3d")]),
            ProjectManifest(skills: ["s": .init(mode: .link, source: "github.com/o/r/../../x", commit: "a1b2c3d")]),
        ]
        for manifest in hostile {
            try manifest.write(to: applier.manifestFile)
            #expect(throws: ProjectManifest.ReadError.self, "\(manifest.skills)") {
                try ProjectManifest.read(from: applier.manifestFile)
            }
        }

        try ProjectManifest(skills: [
            "swiftui@owner": .init(mode: .link, source: "codeberg.org/o/r.js/skills/x", commit: "a1b2c3d4e5"),
            // Skills in hidden directories inside a repository are ordinary.
            "hidden": .init(mode: .link, source: "github.com/o/r/.claude/skills/hidden", commit: "a1b2c3d4e5"),
        ]).write(to: applier.manifestFile)
        #expect(try ProjectManifest.read(from: applier.manifestFile)?.skills.count == 2)
        // The repository itself is still a directory of its own under downloads/.
        #expect(!ProjectManifest.isSafeSource("github.com/.o/r"))
    }

    @Test("pinning a lock entry without a commit is refused instead of writing an unreadable manifest")
    func pinRefusesMissingCommit() throws {
        let fixture = try Fixture()
        var lock = try Self.prepare(fixture, ["skill"])
        var entry = try #require(lock["skill"])
        entry.commit = ""
        lock.upsert(entry)
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)

        #expect(throws: ProjectApplier.ApplyError.noCommitRecorded(["skill"])) {
            try applier.apply(try Self.skills(fixture), mode: .pin, lock: lock)
        }
        #expect(!FileManager.default.fileExists(atPath: applier.manifestFile.path(percentEncoded: false)))
    }

    @Test("a plain apply goes ahead without a manifest it cannot read, and doctor reports it")
    func linkModeToleratesUnreadableManifest() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        try FileManager.default.createDirectory(
            at: applier.manifestFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let foreign = #"{ "skills": ["someone", "else"] }"#
        try foreign.write(to: applier.manifestFile, atomically: true, encoding: .utf8)

        let report = try applier.apply(try Self.skills(fixture), mode: .link, lock: lock, clean: true)

        #expect(report.unreadableManifest != nil)
        #expect(report.created == ["skill"])
        #expect(!report.manifestUpdated)
        #expect(try String(contentsOf: applier.manifestFile, encoding: .utf8) == foreign)
        #expect(ProjectDoctor.diagnose(projectRoot: project).map(\.kind) == [.manifestUnreadable])
    }

    @Test("a directory reached through an alias inside the skill is copied under both names")
    func vendorKeepsAliasedDirectories() throws {
        let fixture = try Fixture()
        let lock = try Self.prepare(fixture, ["skill"])
        let install = fixture.workspace.layout.installLink(name: "skill")
        let scripts = install.appending(path: "scripts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try "echo hi\n".write(to: scripts.appending(path: "run.sh"), atomically: true, encoding: .utf8)
        // `bin` sorts first, so a global visited set would have dropped `scripts`.
        try FileManager.default.createSymbolicLink(
            atPath: install.appending(path: "bin").path(percentEncoded: false),
            withDestinationPath: "scripts"
        )

        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        _ = try applier.apply(try Self.skills(fixture), mode: .vendor, lock: lock)

        let copy = applier.agentSkillDirectory(for: "skill")
        for path in ["bin/run.sh", "scripts/run.sh"] {
            #expect(FileManager.default.fileExists(atPath: copy.appending(path: path).path(percentEncoded: false)), "\(path)")
        }
    }

    @Test("an unchanged .gitignore is left byte for byte, final newline and CRLF included")
    func gitignoreUnchangedStaysUnchanged() {
        #expect(ProjectApplier.rewriteGitignore("node_modules", ignoring: [], dropLegacyEntry: false) == "node_modules")

        let crlf = "node_modules\r\n# >>> skiller\r\n.claude/skills/a\r\n# <<< skiller\r\n"
        #expect(ProjectApplier.rewriteGitignore(crlf, ignoring: ["a"], dropLegacyEntry: false) == crlf)
        #expect(
            ProjectApplier.rewriteGitignore(crlf, ignoring: ["b"], dropLegacyEntry: false)
                == "node_modules\r\n# >>> skiller\r\n.claude/skills/b\r\n# <<< skiller\r\n"
        )
    }

    // MARK: - Install

    @Test("install links the project's own skills and points out unregistered ones")
    func installLinksLocalSkills() async throws {
        let fixture = try Fixture()
        let project = try fixture.project()
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        for name in ["app-metadata", "stray"] {
            let directory = applier.agentSkillDirectory(for: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "---\nname: \(name)\n---\n".write(to: directory.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        }
        try ProjectManifest(skills: ["app-metadata": .init(mode: .local)]).write(to: applier.manifestFile)

        var installer = ProjectInstaller(projectRoot: project, installer: SkillInstaller(workspace: fixture.workspace))
        let report = try await installer.install()

        #expect(report.linked == ["app-metadata"])
        #expect(report.unregistered == ["stray"])
        #expect(try FileManager.default.destinationOfSymbolicLink(
            atPath: applier.link(for: "app-metadata").path(percentEncoded: false)
        ) == "../../.agents/skills/app-metadata")
        #expect(ProjectDoctor.diagnose(projectRoot: project).isEmpty)
    }

    @Test("install moves a clone only this skill uses to the pinned commit")
    func installChecksOutPin() async throws {
        let git = try RollbackTests.Fixture(skills: ["alpha"])
        let first = try await git.setUp()
        try await git.commitUpstream(version: "v2")
        var workspaceInstaller = try git.installer()
        _ = try await workspaceInstaller.sync(update: true)

        let project = git.root.appending(path: "project", directoryHint: .isDirectory)
        let applier = ProjectApplier(projectRoot: project, workspace: workspaceInstaller.workspace)
        try ProjectManifest(skills: [
            "alpha": .init(mode: .link, source: "example.com/o/r/skills/alpha", commit: first),
        ]).write(to: applier.manifestFile)

        var installer = ProjectInstaller(projectRoot: project, installer: try git.installer())
        let report = try await installer.install()

        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.drift.isEmpty)
        #expect(installer.installer.workspace.lock["alpha"]?.commit == first)
        #expect(try git.content(of: "alpha").contains("v1"))
        #expect(applier.isManaged(applier.link(for: "alpha")))
    }

    @Test("install only reports a pin on a shared clone, unless told to move it")
    func installReportsDriftOnSharedClone() async throws {
        let git = try RollbackTests.Fixture(skills: ["alpha", "beta"])
        let first = try await git.setUp()
        let second = try await git.commitUpstream(version: "v2")
        var workspaceInstaller = try git.installer()
        _ = try await workspaceInstaller.sync(update: true)

        let project = git.root.appending(path: "project", directoryHint: .isDirectory)
        let applier = ProjectApplier(projectRoot: project, workspace: workspaceInstaller.workspace)
        try ProjectManifest(skills: [
            "alpha": .init(mode: .link, source: "example.com/o/r/skills/alpha", commit: first),
        ]).write(to: applier.manifestFile)

        var installer = ProjectInstaller(projectRoot: project, installer: try git.installer())
        let report = try await installer.install()
        #expect(report.drift.count == 1)
        #expect(installer.installer.workspace.lock["beta"]?.commit == second)

        let forced = try await installer.install(checkoutPinned: true)
        #expect(forced.drift.isEmpty)
        #expect(installer.installer.workspace.lock["beta"]?.commit == first)
    }
}

/// `sh -n`: parses the script without running it.
enum ProcessRunnerSyntaxCheck {
    static func check(_ script: URL) throws -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-n", script.path(percentEncoded: false)]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
