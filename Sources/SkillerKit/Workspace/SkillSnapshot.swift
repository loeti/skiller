import CryptoKit
import Foundation

/// The files that make up a skill, as copied by `apply --vendor` and checked by `doctor`.
///
/// Copying and hashing walk the tree the same way, so a fresh copy always hashes like its
/// source: symlinks are followed (a copy must not point back into the workspace), and `.git`
/// is skipped (a skill at a repository's root shares its directory with the clone's metadata).
///
/// A symlink is only followed while it stays inside the skill directory. The content comes
/// from someone else's repository and the copy gets committed, so a link to `~/.ssh` would
/// otherwise put private files into a project's history. Links that leave are skipped and
/// reported.
public enum SkillSnapshot {
    static let skippedNames: Set<String> = [".git", ".DS_Store"]

    struct Listing {
        /// Regular files, keyed by their path relative to the skill directory, sorted.
        var files: [(path: String, url: URL)] = []
        /// Relative paths of symlinks that point outside the skill directory.
        var escapingLinks: [String] = []
    }

    static func files(in directory: URL) -> Listing {
        var listing = Listing()
        var ancestors: Set<String> = []
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        walk(root, root: LinkManager.filesystemPath(root), prefix: "", into: &listing, ancestors: &ancestors)
        listing.files.sort { $0.path < $1.path }
        listing.escapingLinks.sort()
        return listing
    }

    private static func walk(
        _ directory: URL,
        root: String,
        prefix: String,
        into listing: inout Listing,
        ancestors: inout Set<String>
    ) {
        // A symlink pointing back up the tree would otherwise recurse forever. Only the
        // directories above this one count: a directory reached a second time through an alias
        // such as `bin -> scripts` is no cycle, and must appear under both names in the copy.
        let key = directory.path(percentEncoded: false)
        guard ancestors.insert(key).inserted else { return }
        defer { ancestors.remove(key) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: LinkManager.filesystemPath(directory))) ?? []
        for name in names.sorted() where !skippedNames.contains(name) {
            let resolved = directory.appending(path: name).resolvingSymlinksInPath().standardizedFileURL
            let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let resolvedPath = LinkManager.filesystemPath(resolved)
            guard resolvedPath == root || resolvedPath.hasPrefix(root + "/") else {
                listing.escapingLinks.append(path)
                continue
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: LinkManager.filesystemPath(resolved),
                isDirectory: &isDirectory
            ) else { continue }  // a dangling link has no content to keep
            if isDirectory.boolValue {
                walk(resolved, root: root, prefix: path, into: &listing, ancestors: &ancestors)
            } else {
                listing.files.append((path, resolved))
            }
        }
    }

    /// `sha256:<hex>` over every file's relative path and content.
    public static func hash(of directory: URL) throws -> String {
        var hasher = SHA256()
        for file in files(in: directory).files {
            let data = try Data(contentsOf: file.url)
            hasher.update(data: Data("\(file.path)\u{0}\(data.count)\u{0}".utf8))
            hasher.update(data: data)
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Replaces `destination` with a copy of `source`.
    ///
    /// The copy is assembled next to the destination first, so a failure halfway leaves the
    /// previous copy intact rather than half of each.
    ///
    /// - Returns: relative paths of symlinks that were left out because they leave `source`.
    @discardableResult
    public static func copy(from source: URL, to destination: URL) throws -> [String] {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appending(
            path: ".\(destination.lastPathComponent).skiller-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        let listing = files(in: source)
        do {
            for file in listing.files {
                let target = staging.appending(path: file.path, directoryHint: .notDirectory)
                try fileManager.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                // copyItem rather than reading and writing, so an executable script stays one.
                try fileManager.copyItem(at: file.url, to: target)
            }
            if fileManager.fileExists(atPath: LinkManager.filesystemPath(destination)) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: staging, to: destination)
            return listing.escapingLinks
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }
}
