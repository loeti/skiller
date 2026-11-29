import Foundation
import Testing

@testable import SkillerKit

@Suite("SkillRef parsing")
struct SkillRefTests {
    @Test("owner/repo without a skill means the whole repository")
    func parsesRepoSlug() throws {
        let ref = try SkillRef(parsing: "avdlee/swiftui-agent-skill")
        #expect(ref.owner == "avdlee")
        #expect(ref.repo == "swiftui-agent-skill")
        #expect(ref.skillID == nil)
        #expect(ref.gitRef == nil)
        #expect(ref.canonical == "avdlee/swiftui-agent-skill")
    }

    @Test("owner/repo/skill-id pins one skill")
    func parsesSkillSlug() throws {
        let ref = try SkillRef(parsing: "avdlee/swiftui-agent-skill/swiftui-expert-skill")
        #expect(ref.skillID == "swiftui-expert-skill")
        #expect(ref.defaultInstallName == "swiftui-expert-skill")
    }

    @Test("a nested skill path stays intact")
    func parsesNestedSkillPath() throws {
        let ref = try SkillRef(parsing: "rshankras/claude-code-apple-skills/skills/swiftui")
        #expect(ref.skillID == "skills/swiftui")
        #expect(ref.defaultInstallName == "swiftui")
    }

    @Test("a trailing @ref is split off")
    func parsesGitRef() throws {
        let ref = try SkillRef(parsing: "owner/repo/skill@v1.2.0")
        #expect(ref.skillID == "skill")
        #expect(ref.gitRef == "v1.2.0")
        #expect(ref.description == "owner/repo/skill@v1.2.0")
    }

    @Test("https tree URLs carry both ref and path")
    func parsesTreeURL() throws {
        let ref = try SkillRef(parsing: "https://github.com/owner/repo/tree/main/skills/swiftui")
        #expect(ref.owner == "owner")
        #expect(ref.repo == "repo")
        #expect(ref.gitRef == "main")
        #expect(ref.skillID == "skills/swiftui")
    }

    @Test("a link to the SKILL.md itself resolves to its directory")
    func parsesBlobURLToDirectory() throws {
        let ref = try SkillRef(parsing: "https://github.com/owner/repo/blob/main/skills/swiftui/SKILL.md")
        #expect(ref.skillID == "skills/swiftui")
    }

    @Test("the .git suffix is dropped")
    func stripsGitSuffix() throws {
        #expect(try SkillRef(parsing: "https://github.com/owner/repo.git").repo == "repo")
        #expect(try SkillRef(parsing: "git@github.com:owner/repo.git").repo == "repo")
    }

    @Test("a bare name is rejected")
    func rejectsBareName() {
        #expect(throws: SkillRef.ParseError.self) {
            try SkillRef(parsing: "just-a-name")
        }
    }

    @Test("Forgejo and Gitea tree URLs carry ref and path")
    func parsesForgejoURL() throws {
        let ref = try SkillRef(parsing: "https://codeberg.org/owner/repo/src/branch/main/skills/swiftui")
        #expect(ref.host == "codeberg.org")
        #expect(ref.repoSlug == "codeberg.org/owner/repo")
        #expect(ref.gitRef == "main")
        #expect(ref.skillID == "skills/swiftui")
        #expect(try SkillRef(parsing: "https://git.example.org/o/r/src/tag/v1/s/SKILL.md").skillID == "s")
    }

    @Test("GitLab tree URLs carry ref and path, behind the dash")
    func parsesGitLabURL() throws {
        let ref = try SkillRef(parsing: "https://gitlab.com/owner/repo/-/tree/v2/skills/x")
        #expect(ref.host == "gitlab.com")
        #expect(ref.owner == "owner")
        #expect(ref.repo == "repo")
        #expect(ref.gitRef == "v2")
        #expect(ref.skillID == "skills/x")
    }

    @Test("a GitLab project in a nested group is refused rather than misread")
    func rejectsNestedGitLabGroups() {
        #expect(throws: SkillRef.ParseError.self) {
            try SkillRef(parsing: "https://gitlab.com/group/sub/repo/-/tree/main/x")
        }
    }

    @Test("a GitLab project URL in a nested group is refused even without the dash")
    func rejectsNestedGitLabProjectURL() throws {
        #expect(throws: SkillRef.ParseError.nestedNamespace("https://gitlab.com/group/subgroup/project")) {
            try SkillRef(parsing: "https://gitlab.com/group/subgroup/project")
        }
        // GitHub has no nesting; extra components there are just other pages.
        #expect(try SkillRef(parsing: "https://github.com/owner/repo/issues").repo == "repo")
    }

    @Test("SSH forms work for any host")
    func parsesSSHForms() throws {
        let scp = try SkillRef(parsing: "git@codeberg.org:owner/repo.git")
        #expect(scp.host == "codeberg.org")
        #expect(scp.cloneURL?.absoluteString == "https://codeberg.org/owner/repo.git")

        let url = try SkillRef(parsing: "ssh://git@forge.example.com:2222/owner/repo.git")
        #expect(url.host == "forge.example.com")
        #expect(url.owner == "owner")
        #expect(url.repo == "repo")
        #expect(url.skillID == nil)
    }

    @Test("a host prefix in front of owner/repo selects that host")
    func parsesHostPrefixedSlug() throws {
        let ref = try SkillRef(parsing: "Codeberg.org/owner/repo/skills/x@main")
        #expect(ref.host == "codeberg.org")
        #expect(ref.skillID == "skills/x")
        #expect(ref.gitRef == "main")
        // Without a dot it is still an owner on GitHub.
        #expect(try SkillRef(parsing: "owner/repo/skill").host == "github.com")
        #expect(try SkillRef(parsing: "github.com/owner/repo").repoSlug == "owner/repo")
    }

    @Test("GitHub owner and repo are stored in one case, other hosts as written")
    func canonicalCaseOnGitHub() throws {
        let mixed = try SkillRef(parsing: "https://github.com/AvdLee/Xcode-Build-Optimization-Agent-Skill/tree/main/skills/x")
        let lower = try SkillRef(parsing: "avdlee/xcode-build-optimization-agent-skill/skills/x")
        #expect(mixed.repoSlug == lower.repoSlug)
        #expect(mixed.repoSlug == "avdlee/xcode-build-optimization-agent-skill")
        // The skill path is a path inside the clone, which git compares exactly.
        #expect(try SkillRef(parsing: "Owner/Repo/Skills/X").skillID == "Skills/X")

        #expect(try SkillRef(parsing: "git.example.org/Team/Skills").repoSlug == "git.example.org/Team/Skills")

        // Refs saved by `search` go through the same normalisation when read back.
        let saved = Data(#"{"host":"github.com","owner":"AvdLee","repo":"Repo","skillID":"x"}"#.utf8)
        #expect(try JSONDecoder().decode(SkillRef.self, from: saved).repoSlug == "avdlee/repo")
    }

    @Test("clone URL is derived from host, owner and repo")
    func buildsCloneURL() throws {
        let ref = try SkillRef(parsing: "owner/repo/skill")
        #expect(ref.cloneURL?.absoluteString == "https://github.com/owner/repo.git")
    }
}
