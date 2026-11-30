import Foundation
import Testing
@testable import Grove

/// End-to-end checks against real git repositories built by `scripts/make-fixtures.sh`.
/// Removals go to the Trash and are undone at the end of each test, so nothing is left behind.
@MainActor
@Suite(.serialized)
final class GroveTests {
    let base: String
    let root: String
    let store: GroveStore

    init() async throws {
        base = FileManager.default.temporaryDirectory.appending(path: "grove-tests-\(UUID().uuidString)").path
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/make-fixtures.sh").path
        let result = await Shell.run("/bin/bash", [script, base], timeout: 120)
        try #require(result.ok, "fixture script failed: \(result.stderr)")
        root = Scanner.normalize(base + "/code")
        store = GroveStore(rootPath: root, support: SupportFolder(url: URL(fileURLWithPath: base + "/support")))
        await store.scan()
    }

    isolated deinit {
        try? FileManager.default.removeItem(atPath: base)
    }

    private func item(_ name: String) throws -> GroveItem {
        try #require(store.items.first { $0.name == name }, "no item named \(name)")
    }

    private func git(_ path: String, _ args: String...) async -> ShellResult {
        await Git.run(path, args)
    }

    private func sh(_ script: String) async throws {
        let setup = """
        set -euo pipefail
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        export GIT_AUTHOR_NAME="Fern Example" GIT_AUTHOR_EMAIL="fern@example.com"
        export GIT_COMMITTER_NAME="Fern Example" GIT_COMMITTER_EMAIL="fern@example.com"

        """
        let result = await Shell.run("/bin/bash", ["-c", setup + script], timeout: 60)
        try #require(result.ok, "\(result.stderr)")
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func undo(_ undoManager: UndoManager) async {
        undoManager.undo()
        // The undo handler hops to a task; give it a moment to start.
        try? await Task.sleep(for: .milliseconds(100))
    }

    private func undoManager() -> UndoManager {
        let manager = UndoManager()
        manager.groupsByEvent = false
        store.undoManager = manager
        return manager
    }

    // MARK: Scanning

    @Test func classifiesEveryKindOfCheckout() throws {
        #expect(store.items.filter { $0.kind == .repository }.count == 8)
        #expect(store.items.filter { $0.kind == .worktree }.count == 7)
        #expect(store.items.filter { $0.kind == .folder }.count == 2)

        let login = try item("nebula-api-login")
        #expect(login.parentPath == root + "/nebula-api")
        #expect(login.git?.isMerged == true)
        #expect(store.cleanupReason(login) == .merged)

        let pagination = try item("nebula-api-pagination")
        #expect(pagination.git?.upstreamGone == true)
        #expect(store.cleanupReason(pagination) == .remoteDeleted)

        let search = try item("nebula-api-search")
        #expect(search.uncommitted == 1)
        #expect(store.needsAttention(search))
        #expect(store.cleanupReason(search) == nil)

        let missing = try item("nebula-api-experiment")
        #expect(missing.isMissing)
        #expect(missing.isInsideRoot)
        #expect(missing.adminDir != nil)

        let nested = try item("review-pr-42")
        #expect(nested.isNestedInParent)

        let external = try item("nebula-cache-spike")
        #expect(!external.isInsideRoot)
        #expect(external.git?.isMerged == false, "never carried commits of its own")
        #expect(store.cleanupReason(external) == .idleWorktree)

        #expect(try item("acme-portal").group == "clients")
        #expect(store.cleanupReason(try item("pixel-garden")) == .dormantRepository)
        #expect(store.cleanupReason(try item("retro-weather")) == .dormantRepository)
        #expect(store.cleanupReason(try item("ledger-cli")) == nil, "has an unpushed commit")
        #expect(try item("ledger-cli").git?.unpushed == 1)
        #expect(try item("recipe-notes").git?.remoteURL == nil)
    }

    @Test func aFreshAgentWorktreeIsNotOfferedForRemoval() async throws {
        let repo = root + "/nebula-api"
        let fresh = try item("sleepy-otter")
        #expect(fresh.git?.headSHA == (try item("nebula-api")).git?.headSHA, "sits at main's tip")
        #expect(fresh.git?.isMerged == false)
        #expect(store.cleanupReason(fresh) == nil)
        #expect(!store.items(for: .cleanup).contains { $0.id == fresh.id })

        // Catching up with main isn't work of its own either.
        try await sh("""
        cd '\(repo)'
        echo more >> notes.txt
        git commit -qam "More notes"
        git push -q origin main
        git -C '\(fresh.path)' merge -q --ff-only origin/main
        """)
        await store.scan()
        #expect(try item("sleepy-otter").git?.isMerged == false)
        #expect(store.cleanupReason(try item("sleepy-otter")) == nil)

        // Once a commit made on the branch lands in main, the worktree is finished.
        try await sh("""
        cd '\(fresh.path)'
        echo done >> notes.txt
        git commit -qam "Finish the otter work"
        cd '\(repo)'
        git merge -q --ff-only agent/sleepy-otter
        git push -q origin main
        """)
        await store.scan()
        #expect(store.cleanupReason(try item("sleepy-otter")) == .merged)
    }

    @Test func repeatedScansAgree() async throws {
        let first = store.items.map { "\($0.path) \($0.git?.branch ?? "-") \($0.uncommitted) \($0.unpushed)" }.sorted()
        await store.scan()
        let second = store.items.map { "\($0.path) \($0.git?.branch ?? "-") \($0.uncommitted) \($0.unpushed)" }.sorted()
        #expect(first == second)
    }

    // MARK: Removing

    @Test func trashingAWorktreeCanBeUndone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let login = try item("nebula-api-login")
        let admin = try #require(login.adminDir)

        let plan = store.makeTrashPlan([login.path])
        #expect(plan.folders == [login.path])
        #expect(plan.admins == [admin])
        #expect(plan.warningCount == 0)

        undoManager.beginUndoGrouping()
        await store.performTrash(plan)
        undoManager.endUndoGrouping()

        #expect(!FileManager.default.fileExists(atPath: login.path))
        #expect(!FileManager.default.fileExists(atPath: admin))
        #expect(!(await git(root + "/nebula-api", "worktree", "list")).stdout.contains("nebula-api-login"))

        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: login.path) && FileManager.default.fileExists(atPath: admin) }

        #expect(FileManager.default.fileExists(atPath: login.path))
        #expect((await git(root + "/nebula-api", "worktree", "list")).stdout.contains("nebula-api-login"))
        #expect((await git(login.path, "status", "--porcelain")).ok)
    }

    @Test func trashingARepositoryTakesItsWorktreesAndCanBeUndone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("nebula-api")
        let plan = store.makeTrashPlan([repo.path])

        let names = Set(plan.entries.map(\.item.name))
        #expect(names == ["nebula-api", "nebula-api-login", "nebula-api-search", "nebula-api-pagination",
                          "nebula-cache-spike", "nebula-api-experiment", "review-pr-42", "sleepy-otter"])
        // Nested worktrees go along inside the repository folder; nothing to park separately.
        #expect(!plan.folders.contains { $0.hasSuffix("review-pr-42") || $0.hasSuffix("sleepy-otter") })
        #expect(plan.admins.isEmpty)
        #expect(plan.warningCount > 0, "the search worktree has uncommitted work")

        undoManager.beginUndoGrouping()
        await store.performTrash(plan)
        undoManager.endUndoGrouping()
        for folder in plan.folders {
            #expect(!FileManager.default.fileExists(atPath: folder))
        }

        await undo(undoManager)
        await waitFor { plan.folders.allSatisfy { FileManager.default.fileExists(atPath: $0) } }
        for folder in plan.folders {
            #expect(FileManager.default.fileExists(atPath: folder))
        }
        #expect((await git(root + "/nebula-api-search", "status", "--porcelain")).stdout.contains("draft.md"))

        // The restored items come back into the list once the follow-up scan finishes.
        await waitFor { store.phase == .idle && store.items.contains { $0.name == "nebula-api-search" } }
        #expect(store.items.contains { $0.name == "nebula-api-search" })
        #expect(store.items.count == 17)
    }

    @Test func forgettingAMissingWorktreeCanBeUndone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let missing = try item("nebula-api-experiment")
        let plan = store.makeTrashPlan([missing.path])
        #expect(plan.onlyForgetsMissing)
        #expect(plan.folders.isEmpty)

        undoManager.beginUndoGrouping()
        await store.performTrash(plan)
        undoManager.endUndoGrouping()
        #expect(!(await git(root + "/nebula-api", "worktree", "list")).stdout.contains("experiment"))
        // The branch is free again once git forgets the worktree.
        #expect((await git(root + "/nebula-api", "branch", "--format=%(worktreepath)", "--list", "old/experiment")).trimmed.isEmpty)

        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: missing.adminDir ?? "") }
        #expect((await git(root + "/nebula-api", "worktree", "list")).stdout.contains("experiment"))
    }

    // MARK: Kept files

    @Test func findsIgnoredFilesWorthKeepingButNotDependencies() throws {
        #expect(try item("pixel-garden").git?.localFiles == [".env"])
        #expect(try item("retro-weather").git?.localFiles == [])
        #expect(KeptFiles.isWorthKeeping("apps/web/.env.local"))
        #expect(KeptFiles.isWorthKeeping(".dev.vars"))
        #expect(KeptFiles.isWorthKeeping(".claude/settings.local.json"))
        #expect(KeptFiles.isWorthKeeping("certs/dev.pem"))
        #expect(!KeptFiles.isWorthKeeping("dist/app.js"))
        #expect(!KeptFiles.isWorthKeeping(".DS_Store"))
    }

    @Test func removingARepositoryKeepsItsFilesForTheNextClone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("pixel-garden")
        let plan = store.makeTrashPlan([repo.path])
        #expect(plan.entries.first?.keeps == [".env"])
        #expect(plan.warningCount(keepingFiles: true) == 0)
        #expect(plan.warningCount(keepingFiles: false) == 1)

        undoManager.beginUndoGrouping()
        await store.performTrash(plan)
        undoManager.endUndoGrouping()
        #expect(!FileManager.default.fileExists(atPath: repo.path))
        let set = try #require(store.keptSets.first)
        #expect(set.files == [".env"])
        #expect(set.remoteURL == repo.git?.remoteURL)
        let mode = try FileManager.default.attributesOfItem(atPath: store.support.keptFiles.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)

        // A fresh clone, somewhere else and with the remote spelled differently, is recognised.
        let clone = root + "/garden-again"
        try await sh("git clone -q 'file://\(base)/remotes/pixel-garden.git' '\(clone)'")
        await store.scan()
        let cloned = try item("garden-again")
        #expect(store.keptSet(for: cloned)?.id == set.id)
        #expect(store.recommendations.first?.id == "kept")

        undoManager.beginUndoGrouping()
        await store.putBack(store.filesToPutBack)
        undoManager.endUndoGrouping()
        #expect(try String(contentsOfFile: clone + "/.env", encoding: .utf8) == "API_KEY=fern-test-key\n")
        #expect(store.keptSets.isEmpty)
        #expect(store.keptSet(for: cloned) == nil)

        await undo(undoManager)
        await waitFor { !store.keptSets.isEmpty }
        #expect(!FileManager.default.fileExists(atPath: clone + "/.env"))
        #expect(store.keptSet(for: cloned)?.files == [".env"])

        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: repo.path) }
    }

    @Test func puttingBackNeverReplacesAFileOrLeavesTheRepository() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("pixel-garden")
        try await sh("""
        cd '\(repo.path)'
        mkdir -p config && echo "SECRET=fern" > config/.env.local && echo "PORT=1" > .env.local
        """)
        await store.scan()
        undoManager.beginUndoGrouping()
        await store.performTrash(store.makeTrashPlan([repo.path]))
        undoManager.endUndoGrouping()
        let set = try #require(store.keptSets.first)
        #expect(set.files == [".env", ".env.local", "config/.env.local"])

        // The clone already has its own .env, and its config folder leads somewhere else.
        let clone = root + "/garden-again"
        let outside = base + "/outside"
        try await sh("""
        git clone -q '\(base)/remotes/pixel-garden.git' '\(clone)'
        echo "API_KEY=newer" > '\(clone)/.env'
        mkdir -p '\(outside)' && ln -s '\(outside)' '\(clone)/config'
        """)
        await store.scan()
        undoManager.beginUndoGrouping()
        await store.putBack(store.filesToPutBack)
        undoManager.endUndoGrouping()

        #expect(try String(contentsOfFile: clone + "/.env", encoding: .utf8) == "API_KEY=newer\n")
        #expect(try String(contentsOfFile: clone + "/.env.local", encoding: .utf8) == "PORT=1\n")
        #expect(!FileManager.default.fileExists(atPath: outside + "/.env.local"))
        #expect(store.keptSets.first?.files == [".env", "config/.env.local"], "whatever couldn't go back stays kept")

        await undo(undoManager)
        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: repo.path) }
    }

    @Test func undoingARemovalDropsTheKeptCopies() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("pixel-garden")
        undoManager.beginUndoGrouping()
        await store.performTrash(store.makeTrashPlan([repo.path]))
        undoManager.endUndoGrouping()
        #expect(store.keptSets.count == 1)

        await undo(undoManager)
        await waitFor { store.keptSets.isEmpty }
        #expect(store.keptSets.isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo.path + "/.env"))
    }

    @Test func removingWithoutKeepingLeavesNothingBehind() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("pixel-garden")
        undoManager.beginUndoGrouping()
        await store.performTrash(store.makeTrashPlan([repo.path]), keepingFiles: false)
        undoManager.endUndoGrouping()
        #expect(store.keptSets.isEmpty)

        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: repo.path) }
    }

    @Test func aWorktreesOwnIgnoredFilesAreCalledOut() async throws {
        let repo = root + "/nebula-api"
        let login = try item("nebula-api-login")
        try await sh("""
        echo ".env" >> '\(repo)/.git/info/exclude'
        echo "PORT=1" > '\(repo)/.env'
        echo "PORT=1" > '\(login.path)/.env'
        """)
        await store.scan()
        #expect(store.warnings(for: try item("nebula-api-login")).isEmpty, "same as the repository's copy")

        try await sh("echo 'PORT=2' > '\(login.path)/.env'")
        await store.scan()
        #expect(store.warnings(for: try item("nebula-api-login")) == ["Ignored files that only exist here: .env"])
    }

    @Test func remotesMatchHoweverTheyAreWritten() {
        #expect(RemoteURL.identity("git@github.com:Fern/Moss.git") == RemoteURL.identity("https://github.com/fern/moss"))
        #expect(RemoteURL.identity("https://github.com/fern/moss/") == "github.com/fern/moss")
        #expect(RemoteURL.identity("git@github.com:fern/moss.git") != RemoteURL.identity("git@github.com:fern/moss-fork.git"))
    }

    // MARK: Backups

    private func entries(of archive: URL) async -> Set<String> {
        Set(await Shell.run("/usr/bin/tar", ["-tf", archive.path]).lines.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
    }

    @Test func backupHoldsCodeButNotDependenciesOrHistory() async throws {
        let repo = root + "/moss-site"
        try await sh("""
        cd '\(repo)'
        mkdir -p docs/target
        echo keep > docs/target/notes.md
        printf '.env\\ndist/\\n' > .gitignore
        git add -A docs .gitignore
        git commit -qm "Docs and ignores"
        echo secret > .env
        mkdir -p dist src node_modules/left-pad target/debug .venv/lib
        echo x > dist/app.js
        echo new > src/new.ts
        echo x > node_modules/left-pad/index.js
        echo x > target/debug/app
        echo x > .venv/lib/site.py
        """)
        await store.scan()

        let archive = try await Backups.archive(try item("moss-site"), into: URL(fileURLWithPath: base + "/backups"))
        #expect(archive.lastPathComponent.hasPrefix("moss-site "))
        #expect(archive.pathExtension == "xz")
        let names = await entries(of: archive)
        #expect(names.isSuperset(of: ["moss-site", "moss-site/notes.txt", "moss-site/.gitignore", "moss-site/src/new.ts"]))
        #expect(names.contains("moss-site/docs/target/notes.md"), "git tracks it, so it stays whatever its folder is called")
        for left in ["moss-site/.git", "moss-site/.env", "moss-site/dist", "moss-site/node_modules", "moss-site/target", "moss-site/.venv"] {
            #expect(!names.contains { $0 == left || $0.hasPrefix(left + "/") }, "\(left) shouldn't be in the backup")
        }
        // The working copy, uncommitted edits included.
        let notes = await Shell.run("/usr/bin/tar", ["-xOf", archive.path, "moss-site/notes.txt"])
        #expect(notes.stdout.hasSuffix("edit\n"))

        let again = try await Backups.archive(try item("moss-site"), into: URL(fileURLWithPath: base + "/backups"))
        #expect(again != archive, "a second backup never overwrites the first")
    }

    @Test func backupOfALooseFolderSkipsDependencies() async throws {
        try await sh("mkdir -p '\(root)/scratch/node_modules/x' && echo x > '\(root)/scratch/node_modules/x/i.js'")
        let archive = try await Backups.archive(try item("scratch"), into: URL(fileURLWithPath: base + "/backups"))
        #expect(await entries(of: archive) == ["scratch", "scratch/todo.txt"])
    }

    @Test func aWorktreeBackupIsNamedAfterItsRepository() throws {
        let name = Backups.archiveName(for: try item("nebula-api-login"), at: Date(timeIntervalSince1970: 0))
        #expect(name.hasPrefix("nebula-api (nebula-api-login) 1970-01-01 at "))
    }

    @Test func aFailedBackupMovesNothingToTheTrash() async throws {
        defer { store.stop() }
        let repo = try item("pixel-garden")
        // A file where the backup folder should be, so the folder can't be made.
        try await sh("touch '\(base)/not-a-folder'")
        await store.performTrash(store.makeTrashPlan([repo.path]), backingUpTo: URL(fileURLWithPath: base + "/not-a-folder/backups"))
        #expect(FileManager.default.fileExists(atPath: repo.path))
        #expect(store.items.contains { $0.id == repo.id })
        #expect(store.errorMessage?.contains("nothing was moved to the Trash") == true)
        #expect(store.backupStatus == nil)
        // Backups run before ignored files are kept, so a failed one leaves no copy of its .env behind.
        #expect(repo.git?.localFiles == [".env"])
        #expect(store.keptSets.isEmpty)
        #expect(KeptFiles.load(store.support).isEmpty)
    }

    @Test func backingUpThenTrashingCanBeUndone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("retro-weather")
        let folder = URL(fileURLWithPath: base + "/backups")

        undoManager.beginUndoGrouping()
        await store.performTrash(store.makeTrashPlan([repo.path]), backingUpTo: folder)
        undoManager.endUndoGrouping()
        #expect(!FileManager.default.fileExists(atPath: repo.path))
        let archives = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(archives.count == 1 && archives[0].hasPrefix("retro-weather "))
        #expect(store.toast?.message == "Backed up and moved 1 item to the Trash")

        await undo(undoManager)
        await waitFor { FileManager.default.fileExists(atPath: repo.path) }
        #expect(FileManager.default.fileExists(atPath: repo.path))
    }

    // MARK: Branches

    @Test func deletingStaleBranchesCanBeUndone() async throws {
        defer { store.stop() }
        let undoManager = undoManager()
        let repo = try item("nebula-api")
        let plan = store.makeBranchPlan(scope: [repo.path])
        let names = Set(plan.groups.flatMap(\.branches).map(\.name))
        #expect(names == ["chore/deps", "docs/readme", "fix/typo"], "checked-out branches stay out of the list")

        let before = (await git(repo.path, "rev-parse", "docs/readme")).trimmed
        undoManager.beginUndoGrouping()
        await store.deleteBranches([repo.path: names], from: plan)
        undoManager.endUndoGrouping()
        #expect(!(await git(repo.path, "rev-parse", "--verify", "--quiet", "docs/readme")).ok)

        await undo(undoManager)
        try? await Task.sleep(for: .milliseconds(500))
        #expect((await git(repo.path, "rev-parse", "docs/readme")).trimmed == before)
    }

    @Test func fetchAllUpdatesEveryRemote() async throws {
        defer { store.stop() }
        store.fetchAll()
        await waitFor { store.toast != nil }
        #expect(store.toast?.message == "Fetched 5 repositories")
        await waitFor { store.phase == .idle }
        #expect(try item("nebula-api-pagination").git?.upstreamGone == true)
    }

    // MARK: Remotes

    @Test func remoteURLsBecomeBrowsableLinks() {
        #expect(RemoteURL.web("git@github.com:fern/moss.git")?.absoluteString == "https://github.com/fern/moss")
        #expect(RemoteURL.web("https://github.com/fern/moss.git")?.absoluteString == "https://github.com/fern/moss")
        #expect(RemoteURL.web("ssh://git@gitlab.com/fern/moss.git")?.absoluteString == "https://gitlab.com/fern/moss")
        #expect(RemoteURL.short("git@github.com:fern/moss.git") == "fern/moss")
        #expect(RemoteURL.short("/srv/git/moss.git") == "moss.git (local)")
    }
}
