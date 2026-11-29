import Foundation
import Testing

@testable import SkillerKit

@Suite("Skills sharing one clone")
struct SharedCloneTests {
    typealias Fixture = RollbackTests.Fixture

    @Test("adding a skill with --update moves every other skill from that clone along")
    func updateMovesSiblings() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        let second = try await fixture.commitNewSkill("beta")

        var installer = try fixture.installer()
        let outcomes = try await installer.install(ref: fixture.ref("beta"), forceUpdate: true)

        #expect(outcomes.first?.alsoMoved == ["alpha"])
        #expect(installer.workspace.lock["beta"]?.commit == second)
        #expect(installer.workspace.lock["alpha"]?.commit == second)
        #expect(installer.workspace.lock["alpha"]?.previousCommit == first)
    }

    @Test("a skill pushed after the clone was made is found by fetching once")
    func fetchesForMissingSkill() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        _ = try await fixture.setUp()
        let second = try await fixture.commitNewSkill("beta")

        var installer = try fixture.installer()
        let outcomes = try await installer.install(ref: fixture.ref("beta"))

        #expect(outcomes.map(\.name) == ["beta"])
        #expect(installer.workspace.lock["beta"]?.commit == second)
        // The fetch moved the shared working tree, so the lock has to say so for alpha too.
        #expect(installer.workspace.lock["alpha"]?.commit == second)
    }

    @Test("a skill missing at the tip as well still fails, after a single fetch")
    func missingEverywhereFails() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        _ = try await fixture.setUp()

        var installer = try fixture.installer()
        await #expect(throws: SkillDiscovery.ResolutionError.self) {
            try await installer.install(ref: fixture.ref("nope"))
        }
    }

    @Test("a failed add puts the fetched clone back, so the other skills match the lock again")
    func failedAddRestoresClone() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        try await fixture.commitUpstream(version: "v2")

        var installer = try fixture.installer()
        await #expect(throws: SkillDiscovery.ResolutionError.self) {
            try await installer.install(ref: fixture.ref("nope"))
        }

        #expect(try await fixture.head() == first)
        #expect(installer.workspace.lock["alpha"]?.commit == first)
        #expect(try fixture.content(of: "alpha").contains("v1"))
    }

    @Test("add does not fetch over uncommitted edits in the clone")
    func addKeepsLocalEdits() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        try await fixture.commitNewSkill("beta")
        try "edited\n".write(
            to: fixture.clone.appending(path: "skills/alpha/SKILL.md", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )

        var installer = try fixture.installer()
        await #expect(throws: SkillInstaller.InstallError.self) {
            try await installer.install(ref: fixture.ref("beta"))
        }

        #expect(try await fixture.head() == first)
        #expect(try fixture.content(of: "alpha") == "edited\n")
    }

    @Test("install restores a pinned skill that was removed upstream since, at its pinned commit")
    func installRestoresPinRemovedUpstream() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        let pinned = try await fixture.commitNewSkill("gone")
        _ = try await fixture.git(["rm", "-r", "--quiet", "skills/gone"], in: fixture.upstream)
        _ = try await fixture.git(["commit", "--quiet", "-m", "remove gone"], in: fixture.upstream)

        let project = fixture.root.appending(path: "project", directoryHint: .isDirectory)
        let applier = ProjectApplier(projectRoot: project, workspace: fixture.workspace)
        try ProjectManifest(skills: [
            "gone": .init(mode: .link, source: "example.com/o/r/skills/gone", commit: pinned),
        ]).write(to: applier.manifestFile)

        // The clone is shared with alpha, so it only moves when asked to.
        var installer = ProjectInstaller(projectRoot: project, installer: try fixture.installer())
        let refused = try await installer.install()
        #expect(refused.failures.count == 1)
        #expect(refused.failures.first?.contains("--checkout") == true)
        #expect(installer.installer.workspace.lock["gone"] == nil)
        #expect(installer.installer.workspace.lock["alpha"]?.commit == first)
        #expect(try await fixture.head() == first)

        let report = try await installer.install(checkoutPinned: true)
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.installed == ["gone"])
        #expect(installer.installer.workspace.lock["gone"]?.commit == pinned)
        #expect(installer.installer.workspace.lock["alpha"]?.commit == pinned)
        #expect(applier.isManaged(applier.link(for: "gone")))
    }

    @Test("lock entries spelling one GitHub repository in different case share its clone")
    func mixedCaseEntriesShareClone() throws {
        let json = #"""
        {"version": 1, "skills": [
          {"name": "a", "host": "github.com", "owner": "avdlee", "repo": "xcode-skill", "skillPath": "skills/a", "commit": "1111111"},
          {"name": "b", "host": "github.com", "owner": "AvdLee", "repo": "Xcode-Skill", "skillPath": "skills/b", "commit": "1111111"}
        ]}
        """#
        var lock = try JSONDecoder().decode(LockFile.self, from: Data(json.utf8))

        #expect(lock.skillsByClone.count == 1)
        #expect(Set(lock.moveClone("github.com/avdlee/xcode-skill", to: "2222222")) == ["a", "b"])
        #expect(lock["b"]?.owner == "avdlee")
    }

    @Test("sync puts a clone on the newest commit its entries disagree on, whatever their order")
    func syncReconcilesDisagreeingEntries() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        let second = try await fixture.commitNewSkill("beta")
        try await fixture.lockStale(beta: second, cloneAt: first)

        var installer = try fixture.installer()
        let report = try await installer.sync()

        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(try await fixture.head() == second)
        #expect(installer.workspace.lock["alpha"]?.commit == second)
        #expect(installer.workspace.lock["beta"]?.commit == second)
        #expect(report.aligned.contains { $0.hasPrefix("alpha:") })
    }

    @Test("sync restores the locked commit when the clone has drifted")
    func syncRestoresLockedCommit() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        try await fixture.commitUpstream(version: "v2")
        _ = try await fixture.git(["pull", "--quiet"], in: fixture.clone)

        var installer = try fixture.installer()
        _ = try await installer.sync()

        #expect(try await fixture.head() == first)
        #expect(try fixture.content(of: "alpha").contains("v1"))
    }

    @Test("sync leaves a drifted clone with local edits alone, and the lock with it")
    func syncKeepsLockForDirtyClone() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        try await fixture.commitUpstream(version: "v2")
        _ = try await fixture.git(["pull", "--quiet"], in: fixture.clone)
        try "edited\n".write(
            to: fixture.clone.appending(path: "skills/alpha/SKILL.md", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )

        var installer = try fixture.installer()
        let report = try await installer.sync()

        #expect(report.failures.count == 1)
        #expect(installer.workspace.lock["alpha"]?.commit == first)
        #expect(try fixture.content(of: "alpha") == "edited\n")
    }

    @Test("doctor reports entries of one clone that record different commits")
    func doctorReportsInconsistentCommits() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        let first = try await fixture.setUp()
        let second = try await fixture.commitNewSkill("beta")
        try await fixture.lockStale(beta: second, cloneAt: first)

        let issues = await WorkspaceDoctor.diagnose(try Workspace(root: fixture.workspace.root))
        let kinds = issues.map(\.kind)
        #expect(kinds.contains(.inconsistentRepositoryCommit))
        #expect(!kinds.contains(.commitMismatch))

        var installer = try fixture.installer()
        _ = try await installer.sync()
        let after = await WorkspaceDoctor.diagnose(try Workspace(root: fixture.workspace.root))
        #expect(!after.contains { $0.kind == .inconsistentRepositoryCommit || $0.kind == .commitMismatch })
    }

    @Test("doctor reports a clone that is not at the locked commit")
    func doctorReportsCommitMismatch() async throws {
        let fixture = try Fixture(skills: ["alpha"])
        _ = try await fixture.setUp()
        try await fixture.commitUpstream(version: "v2")
        _ = try await fixture.git(["pull", "--quiet"], in: fixture.clone)

        let issues = await WorkspaceDoctor.diagnose(try Workspace(root: fixture.workspace.root))
        let mismatch = issues.first { $0.kind == .commitMismatch }
        #expect(mismatch?.detail.contains("alpha") == true)
        #expect(mismatch?.isRepairableBySync == true)
    }
}

extension RollbackTests.Fixture {
    func ref(_ skill: String) -> SkillRef {
        SkillRef(host: "example.com", owner: "o", repo: "r", skillID: "skills/\(skill)")
    }

    func head() async throws -> String {
        try await git(["rev-parse", "HEAD"], in: clone)
    }

    /// Adds a skill upstream that the existing clone does not have yet.
    @discardableResult
    func commitNewSkill(_ name: String) async throws -> String {
        let directory = upstream.appending(path: "skills/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "---\nname: \(name)\n---\n".write(
            to: directory.appending(path: "SKILL.md", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        _ = try await git(["add", "-A"], in: upstream)
        _ = try await git(["commit", "--quiet", "-m", "add \(name)"], in: upstream)
        return try await git(["rev-parse", "HEAD"], in: upstream)
    }

    /// The state an older skiller left behind: `beta` locked at a newer commit than `alpha`,
    /// with the clone checked out at the older one, where `beta` does not exist.
    func lockStale(beta commit: String, cloneAt older: String) async throws {
        var workspace = try Workspace(root: workspace.root)
        let entry = LockedSkill(
            name: "beta",
            host: "example.com",
            owner: "o",
            repo: "r",
            skillPath: "skills/beta",
            commit: commit
        )
        try workspace.updateLock { $0.upsert(entry) }
        _ = try await git(["fetch", "--quiet", "origin"], in: clone)
        _ = try await git(["-c", "advice.detachedHead=false", "checkout", "--quiet", older], in: clone)
    }
}
