import Foundation

/// Compressed copies of a checkout's code, saved before it goes to the Trash. An archive holds
/// what git tracks plus new files nobody has committed yet. Ignored files, dependency and build
/// folders, and git history stay out, so it stays small and doesn't depend on any remote.
enum Backups {
    static let defaultFolder = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appending(path: "Grove Backups", directoryHint: .isDirectory)

    /// Folders a package manager or build makes again. Left out unless git tracks what's in them.
    static let regenerable: Set<String> = [
        "node_modules", "bower_components", ".pnpm-store",
        ".venv", "venv", "__pycache__", ".tox", ".mypy_cache", ".pytest_cache", ".ruff_cache",
        "target", ".build", "DerivedData", "Pods", ".gradle",
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".terraform", ".direnv",
    ]

    enum Failure: LocalizedError {
        case insideItem
        case unlisted
        case archiveFailed(String)

        var errorDescription: String? {
            switch self {
            case .insideItem: "The backup folder is inside it, so the backup would go to the Trash too. Choose another backup folder in Settings."
            case .unlisted: "Git couldn't list its files."
            case .archiveFailed(let message): message
            }
        }
    }

    /// Archives `item` into `folder` as `.tar.xz` and returns where the archive landed.
    /// The archive only appears under its final name once it's complete.
    @concurrent
    static func archive(_ item: GroveItem, into folder: URL, at date: Date = Date()) async throws -> URL {
        let source = URL(fileURLWithPath: Scanner.normalize(item.path))
        let destination = Scanner.normalize(folder.path)
        guard !(destination + "/").hasPrefix(source.path + "/") else { throw Failure.insideItem }

        let files = try await files(in: source.path, isCheckout: item.git != nil)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        // Entries go in under the folder's own name, so the archive unpacks into one folder.
        let top = source.lastPathComponent
        let list = fm.temporaryDirectory.appending(path: "grove-backup-\(UUID().uuidString)")
        try Data(([top] + files.map { "\(top)/\($0)" }).joined(separator: "\0").utf8).write(to: list)
        defer { try? fm.removeItem(at: list) }

        let target = unusedURL(in: folder, named: archiveName(for: item, at: date))
        let partial = folder.appending(path: ".\(target.lastPathComponent).partial")
        let result = await Shell.run("/usr/bin/tar", [
            "-c", "--no-recursion", "--no-mac-metadata", "--no-xattrs",
            "-J", "--options", "xz:threads=0",
            "-f", partial.path,
            "-C", source.deletingLastPathComponent().path,
            "--null", "-T", list.path,
        ], environment: ["COPYFILE_DISABLE": "1"], timeout: 900)
        guard result.ok else {
            try? fm.removeItem(at: partial)
            let reason = result.stderr.split(separator: "\n").first.map { String($0) } ?? "tar exited with status \(result.status)."
            throw Failure.archiveFailed(reason)
        }
        try fm.moveItem(at: partial, to: target)
        return target
    }

    /// Paths relative to `path` that belong in its backup. A checkout lists what git tracks plus
    /// untracked files it doesn't ignore; anything else is walked, skipping regenerable folders.
    static func files(in path: String, isCheckout: Bool) async throws -> [String] {
        guard isCheckout else { return folderFiles(path) }
        let skip = regenerable.sorted().map { "--exclude=\($0)" }
        let tracked = await Git.run(path, ["ls-files", "-z", "--cached"], timeout: 120)
        let untracked = await Git.run(path, ["ls-files", "-z", "--others", "--exclude-standard"] + skip, timeout: 120)
        guard tracked.ok, untracked.ok else { throw Failure.unlisted }

        var seen = Set<String>()
        let fm = FileManager.default
        return (tracked.stdout + untracked.stdout)
            .split(separator: "\0")
            .map(String.init)
            // A trailing slash marks a nested repository, which git doesn't look inside.
            .filter { !$0.hasSuffix("/") && seen.insert($0).inserted }
            // Tracked files deleted from the working tree, or outside a sparse checkout, aren't there to archive.
            .filter { (try? fm.attributesOfItem(atPath: "\(path)/\($0)")) != nil }
    }

    private static func folderFiles(_ path: String) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: path) else { return [] }
        var files: [String] = []
        while let relative = walker.nextObject() as? String {
            let name = (relative as NSString).lastPathComponent
            let isDirectory = walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory
            if isDirectory {
                if name == ".git" || regenerable.contains(name) { walker.skipDescendants() }
            } else if name != ".git", name != ".DS_Store" {
                files.append(relative)
            }
        }
        return files
    }

    /// `nebula-api 2026-10-31 at 14.05`, with a worktree named after its repository too.
    static func archiveName(for item: GroveItem, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm"
        var name = item.name
        if item.kind == .worktree, let parent = item.parentPath {
            name = "\((parent as NSString).lastPathComponent) (\(item.name))"
        }
        return "\(name) \(formatter.string(from: date))"
    }

    private static func unusedURL(in folder: URL, named base: String) -> URL {
        var candidate = folder.appending(path: "\(base).tar.xz")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appending(path: "\(base) \(n).tar.xz")
            n += 1
        }
        return candidate
    }
}
