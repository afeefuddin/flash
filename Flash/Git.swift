import Foundation

struct Worktree: Identifiable, Hashable, Sendable {
    let path: String
    var branch: String?
    var head = ""
    var isMain = false
    var isLocked = false
    /// The folder is gone but Git still has a record of it.
    var isMissing = false
    /// The machine it's on. Nil for this Mac.
    var host: String?

    var place: Place { Place(path, on: host) }
    var id: String { place.id }
    var folder: String { (path as NSString).lastPathComponent }
    var title: String { branch ?? "Detached at \(head.prefix(7))" }
}

struct GitStatus: Equatable, Sendable {
    /// Nil until checked, or when the check failed. Never treat that as "no changes".
    var changes: Int?
    var isUnresponsive = false
    /// Commits relative to the trunk. Nil when the two can't be compared, which must not read as "merged".
    var ahead: Int?
    var behind: Int?
    /// Lines added and removed since leaving the trunk.
    var lines: LineChanges?
    var subject = ""
    var committed: Date?
}

struct LineChanges: Equatable, Sendable {
    var added = 0
    var removed = 0
}

/// A file with uncommitted work, and so something that discarding would lose or bring back.
struct FileChange: Identifiable, Equatable, Sendable {
    enum Kind { case new, edited, deleted, renamed }
    let path: String
    let kind: Kind
    var id: String { path }
}

enum Git {
    static func worktrees(in project: Place) async throws -> [Worktree] {
        let list = ["worktree", "list", "--porcelain"]
        let output: String
        do {
            output = try await run(list + ["-z"], in: project)
        } catch let error as CommandError where error.message.contains("unknown switch") {
            output = try await run(list, in: project).replacing("\n", with: "\0") // Git before 2.36, as on Ubuntu 22.04.
        }
        return parseWorktrees(output).map {
            var worktree = $0
            worktree.host = project.host
            return worktree
        }
    }

    /// The project a folder belongs to, whichever worktree or subfolder it is.
    static func mainFolder(of folder: Place) async throws -> Place {
        // An SSH session starts in the home folder, so a path from there needs no ~, which git wouldn't understand.
        let isHome = folder.host != nil && (folder.path == "~" || folder.path.hasPrefix("~/"))
        let start = isHome ? Place("./" + folder.path.dropFirst(2), on: folder.host) : folder
        // Not from `worktrees`, which leaves out bare repositories.
        let output = try await run(["worktree", "list", "--porcelain"], in: start)
        guard let first = output.split(separator: "\n").first, first.hasPrefix("worktree ") else {
            throw CommandError(message: "Git didn’t list any worktrees.")
        }
        return Place(String(first.dropFirst("worktree ".count)), on: folder.host)
    }

    /// The ref every worktree is compared against: the remote's default branch, or the main checkout's branch.
    static func trunk(in project: Place, worktrees: [Worktree]) async -> String {
        if let ref = try? await run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: project) {
            return ref.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return worktrees.first?.branch ?? "HEAD"
    }

    /// Asks the project rather than the worktree, so commit facts are quick even when the worktree's own disk is not.
    static func history(of worktree: Worktree, trunk: String, project: Place) async -> GitStatus {
        let range = "\(trunk)...\(worktree.head)"
        async let commit = run(["log", "-1", "--format=%ct%x00%s", worktree.head, "--"], in: project)
        async let distance = run(["rev-list", "--left-right", "--count", range, "--"], in: project)
        async let committed = run(["diff", "--shortstat", "--no-ext-diff", range, "--"], in: project)

        var status = GitStatus()
        status.lines = (try? await committed).map(parseLineChanges)
        // A repository without commits has neither of these; that is not a failure.
        if let fields = try? await commit.split(separator: "\0", maxSplits: 1), let seconds = fields.first.flatMap({ Double($0) }) {
            status.committed = Date(timeIntervalSince1970: seconds)
            status.subject = fields.count > 1 ? fields[1].trimmingCharacters(in: .newlines) : ""
        }
        if let counts = try? await distance.split(whereSeparator: \.isWhitespace).compactMap({ Int($0) }), counts.count == 2 {
            status.behind = counts[0]
            status.ahead = counts[1]
        }
        return status
    }

    /// Reads every file's metadata, so this is the slow one.
    static func changes(in worktree: Worktree) async throws -> Int {
        countChanges(try await run(["status", "--porcelain=v2", "-z"], in: worktree.place))
    }

    /// Every file that differs from the last commit, staged or not. Ignored files are left out.
    static func changedFiles(in worktree: Worktree) async throws -> [FileChange] {
        parseChangedFiles(try await run(["status", "--porcelain", "-z", "--untracked-files=all"], in: worktree.place))
    }

    /// Like the count in `history`, but with uncommitted edits to tracked files included.
    static func lineChanges(in worktree: Worktree, trunk: String) async throws -> LineChanges {
        parseLineChanges(try await run(["diff", "--shortstat", "--no-ext-diff", "--merge-base", trunk, "--"], in: worktree.place))
    }

    // MARK: Changing things

    /// Deletes a worktree's folder and Git's record of it. Unless forced, Git refuses if there is uncommitted work.
    /// Refuses if it has moved to another commit since the user was shown it, as those commits could be lost.
    static func remove(_ worktree: Worktree, force: Bool, project: Place) async throws {
        guard try await worktrees(in: project).first(where: { $0.path == worktree.path })?.head == worktree.head else {
            throw CommandError(message: "It changed since it was checked, so it was kept. Try again to see what’s new.")
        }
        _ = try await run(["worktree", "remove"] + (force ? ["--force"] : []) + ["--", worktree.path], in: project, timeout: nil)
    }

    /// Deletes a branch, provided it still points at the commit the user was shown.
    static func deleteBranch(_ branch: String, at head: String, project: Place) async throws {
        let current = try await run(["rev-parse", "--verify", "refs/heads/\(branch)"], in: project)
        guard current.trimmingCharacters(in: .whitespacesAndNewlines) == head else {
            throw CommandError(message: "The branch \(branch) has new commits, so it was kept.")
        }
        _ = try await run(["branch", "-D", "--", branch], in: project)
    }

    /// Returns a worktree to its last commit. Edits and new files are lost; ignored files such as .env stay.
    /// Refuses if other files have changed since the user was shown the list.
    static func discard(_ files: [FileChange], in worktree: Worktree) async throws {
        guard try await changedFiles(in: worktree) == files else {
            throw CommandError(message: "Its files changed since the list was made, so nothing was discarded. Try again to see what’s new.")
        }
        // Checking out files alone would leave staged work behind.
        _ = try await run(["reset", "--hard", "--quiet"], in: worktree.place, timeout: nil)
        _ = try await run(["clean", "-f", "-d", "--quiet"], in: worktree.place, timeout: nil)
    }

    // MARK: Parsing

    static func parseWorktrees(_ output: String) -> [Worktree] {
        var result: [Worktree] = []
        // Records are separated by an empty field. The first is always the main one.
        for (index, record) in output.components(separatedBy: "\0\0").enumerated() {
            var worktree: Worktree?
            var isBare = false
            for field in record.split(separator: "\0") {
                let parts = field.split(separator: " ", maxSplits: 1)
                let value = parts.count > 1 ? String(parts[1]) : ""
                switch parts[0] {
                case "worktree": worktree = Worktree(path: value, isMain: index == 0)
                case "HEAD": worktree?.head = value
                case "branch": worktree?.branch = value.replacing(/^refs\/heads\//, with: "")
                case "locked": worktree?.isLocked = true
                case "prunable": worktree?.isMissing = true
                case "bare": isBare = true
                default: break
                }
            }
            if let worktree, !isBare { result.append(worktree) }
        }
        return result
    }

    /// Reads "3 files changed, 10 insertions(+), 2 deletions(-)", where either count may be absent.
    static func parseLineChanges(_ output: String) -> LineChanges {
        LineChanges(
            added: output.firstMatch(of: /(\d+) insertion/).flatMap { Int($0.1) } ?? 0,
            removed: output.firstMatch(of: /(\d+) deletion/).flatMap { Int($0.1) } ?? 0
        )
    }

    static func parseChangedFiles(_ output: String) -> [FileChange] {
        var files: [FileChange] = []
        var fields = output.split(separator: "\0").makeIterator()
        while let field = fields.next() {
            let code = field.prefix(2), path = String(field.dropFirst(3))
            let isRename = code.contains("R") || code.contains("C")
            if isRename { _ = fields.next() } // The old path follows as an extra field.
            // Only a nested repository or worktree is listed as a folder, and Git never cleans those.
            if path.hasSuffix("/") { continue }
            let kind: FileChange.Kind = code == "??" || code.first == "A" ? .new : isRename ? .renamed : code.contains("D") ? .deleted : .edited
            files.append(FileChange(path: path, kind: kind))
        }
        return files
    }

    static func countChanges(_ output: String) -> Int {
        var count = 0
        var fields = output.split(separator: "\0").makeIterator()
        while let field = fields.next() {
            count += 1
            if field.hasPrefix("2 ") { _ = fields.next() } // Renames carry their old path as an extra field.
        }
        return count
    }

    // MARK: Running git

    static func run(_ arguments: [String], in place: Place, timeout: TimeInterval? = 30) async throws -> String {
        // Never take index.lock: watching a worktree must not break a commit happening inside it.
        let command = ["/usr/bin/env", "GIT_OPTIONAL_LOCKS=0", "LC_ALL=C", "git", "-C", place.path] + arguments
        return try await Shell.run(command, at: place, timeout: timeout)
    }
}
