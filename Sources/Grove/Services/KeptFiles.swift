import AppKit

/// Ignored files Grove copied aside when it removed a repository, so they can go back in if
/// the repository is cloned again.
struct KeptSet: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    /// Where the repository was when it was removed.
    var path: String
    var remoteURL: String
    /// Relative to the repository.
    var files: [String]
    var keptAt: Date
}

/// What putting a kept set back changed, kept so it can be undone.
struct PutBackRecord: Sendable {
    var set: KeptSet
    var repository: String
    /// Moved from the kept set into the repository.
    var moved: [String]
    /// Already in the repository with the same contents, so the kept copy was dropped.
    var matched: [String]
}

enum KeptFiles {
    static let sizeLimit: Int64 = 1 << 20

    /// Secrets and machine-local settings: things a clone can't bring back and no build
    /// regenerates. Folders git ignores whole (dependencies, build output) never get this far.
    static func isWorthKeeping(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name.hasPrefix(".env") || name.hasPrefix(".dev.vars") { return true }
        if ["pem", "key", "p12"].contains((name as NSString).pathExtension) { return true }
        return name.contains(".local.") || name.hasSuffix(".local")
    }

    /// Ignored files in a checkout that are worth keeping. `--directory` lists a wholly
    /// ignored folder as one entry instead of walking it, so `node_modules` stays cheap.
    @concurrent
    static func list(in path: String) async -> [String] {
        let result = await Git.run(path, ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"])
        guard result.ok else { return [] }
        let files = result.stdout.split(separator: "\0").map(String.init).filter { relative in
            guard !relative.hasSuffix("/"), isWorthKeeping(relative),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path + "/" + relative)
            else { return false }
            // Only regular files: a symlink named `.env` could point anywhere.
            return attributes[.type] as? FileAttributeType == .typeRegular
                && ((attributes[.size] as? NSNumber)?.int64Value ?? .max) <= sizeLimit
        }
        return Array(files.sorted().prefix(50))
    }

    static func load(_ support: SupportFolder) -> [KeptSet] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: support.keptFiles, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> KeptSet? in
            guard let data = try? Data(contentsOf: folder.appending(path: "manifest.json")),
                  var set = try? JSONDecoder().decode(KeptSet.self, from: data)
            else { return nil }
            set.id = folder.lastPathComponent
            return set
        }
        .sorted { $0.keptAt > $1.keptAt }
    }

    /// Copies a repository's local files into the support folder. Returns nil when there's
    /// nothing to keep, and throws rather than keep only some of them.
    @concurrent
    static func keep(_ repository: String, name: String, remoteURL: String, support: SupportFolder) async throws -> KeptSet? {
        let files = await list(in: repository)
        guard !files.isEmpty else { return nil }
        let fm = FileManager.default
        let set = KeptSet(id: UUID().uuidString, name: name, path: repository, remoteURL: remoteURL, files: files, keptAt: Date())
        let folder = support.keptFiles.appending(path: set.id, directoryHint: .isDirectory)
        do {
            try prepare(support)
            for relative in files {
                let destination = folder.appending(path: "files/" + relative)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(atPath: repository + "/" + relative, toPath: destination.path)
            }
            try save(set, support)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return set
    }

    /// Moves kept files into `repository` wherever nothing is in the way. A file already
    /// there with the same contents counts as put back; a different one is left alone, and
    /// the kept copy stays.
    @concurrent
    static func putBack(_ set: KeptSet, into repository: String, support: SupportFolder) async -> PutBackRecord {
        let fm = FileManager.default
        let folder = support.keptFiles.appending(path: set.id, directoryHint: .isDirectory)
        let root = Scanner.normalize(repository)
        var record = PutBackRecord(set: set, repository: root, moved: [], matched: [])
        for relative in set.files {
            let kept = folder.appending(path: "files/" + relative).path
            let destination = root + "/" + relative
            // Only somewhere inside the repository: a clone's symlinked folder can't lead out of it.
            let parent = Scanner.normalize((destination as NSString).deletingLastPathComponent)
            guard !relative.split(separator: "/").contains(".."), parent == root || parent.hasPrefix(root + "/") else { continue }
            if (try? fm.attributesOfItem(atPath: destination)) != nil {
                if fm.contentsEqual(atPath: kept, andPath: destination) {
                    try? fm.removeItem(atPath: kept)
                    record.matched.append(relative)
                }
                continue
            }
            do {
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try fm.moveItem(atPath: kept, toPath: destination)
                record.moved.append(relative)
            } catch {
                debugLog("couldn't put back \(relative): \(error.localizedDescription)")
            }
        }
        var rest = set
        rest.files = set.files.filter { !record.moved.contains($0) && !record.matched.contains($0) }
        if rest.files.isEmpty {
            try? fm.removeItem(at: folder)
        } else {
            try? save(rest, support)
        }
        return record
    }

    /// Takes put-back files out of the repository again and keeps them as before.
    @concurrent
    static func undo(_ record: PutBackRecord, support: SupportFolder) async {
        let fm = FileManager.default
        let folder = support.keptFiles.appending(path: record.set.id, directoryHint: .isDirectory)
        try? prepare(support)
        for relative in record.moved + record.matched {
            let kept = folder.appending(path: "files/" + relative)
            let source = record.repository + "/" + relative
            try? fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            if record.moved.contains(relative) {
                try? fm.moveItem(atPath: source, toPath: kept.path)
            } else {
                try? fm.copyItem(atPath: source, toPath: kept.path)
            }
        }
        try? save(record.set, support)
    }

    /// Deletes kept copies that are no longer needed, such as after the repository came back.
    static func forget(_ sets: [KeptSet], support: SupportFolder) {
        for set in sets {
            try? FileManager.default.removeItem(at: support.keptFiles.appending(path: set.id, directoryHint: .isDirectory))
        }
    }

    @MainActor
    static func discard(_ set: KeptSet, support: SupportFolder) async throws {
        _ = try await NSWorkspace.shared.recycle([support.keptFiles.appending(path: set.id, directoryHint: .isDirectory)])
    }

    /// Only this user can look inside.
    private static func prepare(_ support: SupportFolder) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: support.keptFiles, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.keptFiles.path)
    }

    private static func save(_ set: KeptSet, _ support: SupportFolder) throws {
        let data = try JSONEncoder().encode(set)
        try data.write(to: support.keptFiles.appending(path: "\(set.id)/manifest.json"), options: .atomic)
    }
}
