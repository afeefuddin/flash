import Foundation
import Testing
@testable import Flash

@Suite struct GitParsing {
    @Test func readsEveryKindOfWorktree() {
        let output = [
            "worktree /code/app", "HEAD aaaaaaaaaa", "branch refs/heads/main", "",
            "worktree /code/app wt/fix", "HEAD bbbbbbbbbb", "branch refs/heads/fix/login", "locked on a usb disk", "",
            "worktree /gone", "HEAD cccccccccc", "detached", "prunable gitdir file points to non-existent location", "", "",
        ].joined(separator: "\0")
        let trees = Git.parseWorktrees(output)
        #expect(trees.map(\.path) == ["/code/app", "/code/app wt/fix", "/gone"])
        #expect(trees.map(\.title) == ["main", "fix/login", "Detached at ccccccc"])
        #expect(trees.map(\.isMain) == [true, false, false])
        #expect(trees.map(\.isLocked) == [false, true, false])
        #expect(trees.map(\.isMissing) == [false, false, true])
    }

    @Test func leavesOutBareRepositories() {
        let trees = Git.parseWorktrees("worktree /code/app.git\0bare\0\0worktree /code/a\0HEAD aa\0branch refs/heads/a\0\0")
        #expect(trees.map(\.path) == ["/code/a"])
        #expect(trees.first?.isMain == false)
    }

    /// A stuck disk must cost one process, not one more every refresh.
    @Test func stalledFolderFailsFastInsteadOfPilingUp() async throws {
        let folder = Place(NSTemporaryDirectory()), clock = ContinuousClock(), start = clock.now
        // Ignores being stopped, as a command blocked on a disk does.
        let hang = ["-c", "alias.hang=!trap '' TERM; sleep 5", "hang"]
        await #expect(throws: CommandError.self) { try await Git.run(hang, in: folder, timeout: 1) }
        await #expect(throws: CommandError.self) { try await Git.run(["--version"], in: folder) }
        #expect(clock.now - start < .seconds(4))
        try await Task.sleep(for: .seconds(6))
        #expect(try await Git.run(["--version"], in: folder).hasPrefix("git version"))
    }

    @Test func readsLineChanges() {
        #expect(Git.parseLineChanges(" 3 files changed, 10 insertions(+), 2 deletions(-)\n") == LineChanges(added: 10, removed: 2))
        #expect(Git.parseLineChanges(" 1 file changed, 1 deletion(-)\n") == LineChanges(added: 0, removed: 1))
        #expect(Git.parseLineChanges("") == LineChanges())
    }

    @Test func readsChangedFiles() {
        let output = " M a.txt\0R  new.txt\0old.txt\0 D gone.txt\0A  staged.txt\0?? b c.txt\0?? trees/fix/\0"
        #expect(Git.parseChangedFiles(output) == [
            FileChange(path: "a.txt", kind: .edited), FileChange(path: "new.txt", kind: .renamed),
            FileChange(path: "gone.txt", kind: .deleted), FileChange(path: "staged.txt", kind: .new),
            FileChange(path: "b c.txt", kind: .new),
        ])
    }

    @Test func countsARenameOnce() {
        #expect(Git.countChanges("1 .M N... a.txt\u{0}2 R. N... new.txt\u{0}old.txt\u{0}? extra.txt\u{0}") == 3)
        #expect(Git.countChanges("") == 0)
    }
}

@Suite struct ProcessMatching {
    @Test func deepestWorktreeOwnsTheProcess() {
        let trees = ["/code/app", "/code/app/.worktrees/fix"]
        #expect(ProcessSampler.owner(of: "/code/app/.worktrees/fix/web", among: trees) == "/code/app/.worktrees/fix")
        #expect(ProcessSampler.owner(of: "/code/app/web", among: trees) == "/code/app")
        #expect(ProcessSampler.owner(of: "/code/app-two", among: trees) == nil)
    }

    @Test func findsTheHostApp() {
        #expect(ProcessSampler.appBundle(containing: "/Applications/Zed.app/Contents/MacOS/zed") == "/Applications/Zed.app")
        #expect(ProcessSampler.appBundle(containing: "/Applications/Xcode.app/Contents/Developer/usr/bin/git") == nil)
        #expect(ProcessSampler.appBundle(containing: "/opt/homebrew/bin/node") == nil)
    }

    @Test func leavesOutStatusAfterAFullPath() {
        #expect(ProcessSampler.displayName(arguments: ["/opt/bin/redis-server *:6379"], fallback: "redis-server") == "redis-server")
        #expect(ProcessSampler.displayName(arguments: ["/A/My App.app/Contents/MacOS/My App"], fallback: "My App") == "My App")
    }

    @Test(arguments: [
        (["-zsh"], "zsh"),
        (["node", "/a/node_modules/.bin/vite", "--port", "3000"], "vite"),
        (["node", "--inspect", "/a/node_modules/next/dist/bin/next", "dev"], "next"),
        (["node", "/a/node_modules/@scope/tool/dist/cli.js"], "@scope/tool"),
        (["/usr/bin/python3", "-m", "http.server", "8000"], "http.server"),
        (["node"], "node"),
        (["puma 6.4.2 (tcp://0.0.0.0:3001) [rails]"], "puma"),
        (["redis-server *:6379"], "redis-server"),
        (["nginx: master process nginx"], "nginx"),
        (["/Applications/My App.app/Contents/MacOS/My App"], "My App"),
    ])
    func namesProcessesByWhatTheyRun(arguments: [String], expected: String) {
        #expect(ProcessSampler.displayName(arguments: arguments, fallback: "x") == expected)
    }
}

@Suite struct MapLayout {
    @Test func mainFolderIsFirstHoweverFarBehind() {
        let trees = [Worktree(path: "/a", branch: "a"), Worktree(path: "/main", branch: "x", isMain: true)]
        let layout = ForkLayout(worktrees: trees, statuses: ["/a": GitStatus(behind: 0), "/main": GitStatus(behind: 90)])
        #expect(layout.worktrees.map(\.path) == ["/main", "/a"])
        #expect(layout.branch(at: 0).tip.y < layout.trunkY && layout.branch(at: 1).tip.y > layout.trunkY)
    }

    @Test func branchesNeverCross() {
        let trees = ["a", "b", "c", "d"].map { (name: String) in Worktree(path: "/\(name)", branch: name) }
        let statuses = ["/a": GitStatus(behind: 40), "/b": GitStatus(behind: 0), "/c": GitStatus(ahead: 3, behind: 7)]
        let layout = ForkLayout(worktrees: trees, statuses: statuses)
        #expect(layout.worktrees.map(\.path) == ["/b", "/c", "/a", "/d"])
        // Lower rows drop from further left, so no drop passes through a row above it.
        let forks = layout.worktrees.prefix(3).map { layout.forkX(behind: statuses[$0.path]!.behind!) }
        #expect(forks == forks.sorted(by: >))
    }
}

@Suite struct Cleaning {
    /// Runs against a real repository, because losing someone's work is the failure that matters.
    @Test func gitProtectsUnconfirmedWork() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "flash-\(UUID())")
        let main = root.appending(path: "main"), side = root.appending(path: "side")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String...) async throws {
            _ = try await Git.run(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + arguments, in: Place(main.path))
        }
        try await git("init", "-b", "main")
        try "node_modules\n.env\n".write(to: main.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
        try await git("add", ".")
        try await git("commit", "-m", "Start")
        try await git("worktree", "add", "-b", "side", side.path)

        var worktree = try #require(try await Git.worktrees(in: Place(main.path)).last)
        #expect(worktree.branch == "side")

        // Discarding clears staged, unstaged and new files, and keeps ignored files and worktrees nested inside.
        func write(_ text: String, _ path: String) throws {
            let url = side.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        _ = try await Git.run(["worktree", "add", "--detach", "trees/inner"], in: Place(side.path))
        try write("SECRET", ".env")
        try write("keep", "trees/inner/work.txt")
        try write("node_modules\n.env\nedited\n", ".gitignore")
        try write("staged", "staged.txt")
        _ = try await Git.run(["add", "staged.txt"], in: Place(side.path))
        try write("new", "a folder/new.txt")
        let shown = try await Git.changedFiles(in: worktree)
        #expect(Set(shown.map(\.path)) == [".gitignore", "staged.txt", "a folder/new.txt"])

        // A file that appeared after the list was shown stops the whole thing.
        try write("late", "late.txt")
        await #expect(throws: CommandError.self) { try await Git.discard(shown, in: worktree) }
        #expect(FileManager.default.fileExists(atPath: side.appending(path: "a folder/new.txt").path))

        try await Git.discard(try await Git.changedFiles(in: worktree), in: worktree)
        #expect(try await Git.changedFiles(in: worktree).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: side.appending(path: "a folder").path))
        #expect(try String(contentsOf: side.appending(path: ".gitignore"), encoding: .utf8) == "node_modules\n.env\n")
        #expect(try String(contentsOf: side.appending(path: ".env"), encoding: .utf8) == "SECRET")
        #expect(FileManager.default.fileExists(atPath: side.appending(path: "trees/inner/work.txt").path))
        _ = try await Git.run(["worktree", "remove", "--force", "trees/inner"], in: Place(side.path))
        try? FileManager.default.removeItem(at: side.appending(path: "trees"))

        // Uncommitted work survives an unforced delete.
        try "new".write(to: side.appending(path: "work.txt"), atomically: true, encoding: .utf8)
        #expect(try await Git.changes(in: worktree) == 1)
        await #expect(throws: CommandError.self) { try await Git.remove(worktree, force: false, project: Place(main.path)) }
        #expect(FileManager.default.fileExists(atPath: side.appending(path: "work.txt").path))

        // So does a worktree that gained a commit after it was checked, even when forced.
        _ = try await Git.run(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Late"], in: Place(side.path))
        await #expect(throws: CommandError.self) { try await Git.remove(worktree, force: true, project: Place(main.path)) }
        #expect(FileManager.default.fileExists(atPath: side.appending(path: "work.txt").path))

        worktree = try #require(try await Git.worktrees(in: Place(main.path)).last)
        let history = await Git.history(of: worktree, trunk: "main", project: Place(main.path))
        #expect(history.ahead == 1 && history.behind == 0 && history.subject == "Late")
        try await Git.remove(worktree, force: true, project: Place(main.path))
        #expect(!FileManager.default.fileExists(atPath: side.path))

        // A branch that moved since it was shown is kept.
        let head = worktree.head
        worktree.head = String(repeating: "0", count: 40)
        await #expect(throws: CommandError.self) { try await Git.deleteBranch("side", at: worktree.head, project: Place(main.path)) }
        try await Git.deleteBranch("side", at: head, project: Place(main.path))
        await #expect(throws: CommandError.self) { try await Git.run(["rev-parse", "--verify", "refs/heads/side"], in: Place(main.path)) }
    }
}
