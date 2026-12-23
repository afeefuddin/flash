import Foundation
import Testing
@testable import Flash

@Suite struct RemoteParsing {
    @Test func placesSurviveSaving() {
        for place in [Place("/code/app"), Place("/srv/my app", on: "me@box:2222"), Place("/a", on: "devbox")] {
            #expect(Place(id: place.id) == place)
        }
    }

    @Test func readsAddressesPeopleType() {
        func read(_ text: String) -> [String?]? { SSH.parse(text).map { [$0.host, $0.path] } }
        #expect(read("devbox") == ["devbox", nil])
        #expect(read(" ssh me@10.0.0.4 ") == ["me@10.0.0.4", nil])
        #expect(read("ssh://me@box:2222/srv/app") == ["me@box:2222", "/srv/app"])
        #expect(read("me@box:~/code/app") == ["me@box", "~/code/app"])
        // Never something ssh could take for an option, or more than one word.
        for text in ["", "-oProxyCommand=x", "a b", "me@-x", "box;ls"] { #expect(read(text) == nil) }
    }

    @Test func quotingSurvivesAShell() async throws {
        let words = ["it's", "a  b", "$HOME `id`", "\"q\"", "*", ""]
        let line = (["printf", "[%s]"] + words).map(Shell.quoted).joined(separator: " ")
        #expect(try await Shell.run(["/bin/sh", "-c", line], at: Place("/")) == words.map { "[\($0)]" }.joined())
    }

    @Test func findsHostsInConfig() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "flash-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let extra = folder.appending(path: "extra"), config = folder.appending(path: "config")
        try "Host vm\n  User x\n".write(to: extra, atomically: true, encoding: .utf8)
        try "Include \(extra.path)\nHost devbox other\n  HostName 1.2.3.4\nHost *.internal !no\nHost *\n".write(to: config, atomically: true, encoding: .utf8)
        #expect(SSH.knownHosts(in: config) == ["vm", "devbox", "other"])
    }

    /// Runs the real script in dash, the strictest common Linux shell, against a made-up /proc.
    @Test func readsLinuxProcesses() async throws {
        let proc = FileManager.default.temporaryDirectory.appending(path: "flash proc \(UUID())")
        let files = FileManager.default
        defer { try? files.removeItem(at: proc) }
        func write(_ text: String, _ path: String) throws {
            let url = proc.appending(path: path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func link(_ path: String, to target: String) throws {
            let url = proc.appending(path: path)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }
        func process(_ pid: Int, _ name: String, in directory: String, arguments: [String]) throws {
            try link("\(pid)/cwd", to: directory)
            try write("\(pid) (\(name)) S 1 1 1 0 -1 4194560 900 0 0 0 250 50 0 0 20 0 11 0 7000 1000000 100 18446744073709551615 1 1 0\n", "\(pid)/stat")
            try write(arguments.joined(separator: "\0") + "\0", "\(pid)/cmdline")
        }
        try write("cpu  1 2 3\nbtime 1700000000\nprocesses 5\n", "stat")
        try write("  sl  local_address rem_address   st\n   0: 0100007F:0BB9 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 555 1 0\n   1: 0100007F:1F90 0100007F:0001 01 00000000:00000000 00:00000000 00000000  1000        0 556 1 0\n", "net/tcp")
        try write("  sl  local_address rem_address   st\n", "net/tcp6")
        try process(42, "node (v) x", in: "/srv/my app/web", arguments: ["node", "/srv/my app/node_modules/.bin/vite", "--port", "3001"])
        try process(43, "bash", in: "/srv/my app", arguments: ["-bash"])
        try process(44, "node", in: "/srv/my app-two", arguments: ["node", "other.js"])
        try link("42/fd/7", to: "socket:[555]")
        try link("42/fd/8", to: "socket:[556]")
        try link("43/fd/0", to: "/dev/pts/0")
        try link("self/fd/0", to: "socket:[555]")

        let script = Remote.sampleScript
            .replacing("cd /proc", with: "cd \(Shell.quoted(proc.path))").replacing("/proc/stat", with: Shell.quoted(proc.path + "/stat"))
        let output = try await Shell.run(["/bin/dash", "-c", script, "flash", "/srv/my app", "/other"], at: Place("/"))
        let found = Remote.parse(output)
        #expect(found.map(\.pid) == [42, 43])
        let server = try #require(found.first)
        #expect(server.name == "node (v) x" && server.directory == "/srv/my app/web" && server.startStamp == "7000")
        #expect(server.arguments == ["node", "/srv/my app/node_modules/.bin/vite", "--port", "3001"])
        #expect(server.ports == [3001] && server.cpuSeconds == 300 / Double(sysconf(_SC_CLK_TCK)) && server.memory == UInt64(100 * getpagesize()))
        #expect(found.last?.arguments == ["-bash"] && found.last?.ports == [])
    }
}

/// Everything end to end, through a real SSH server with throwaway keys.
@Suite(.serialized) struct OverSSH {
    @Test @MainActor func worksLikeALocalProject() async throws {
        let files = FileManager.default
        // Git reports real paths, and Foundation leaves /private out of them.
        let root = URL(filePath: "/private" + files.temporaryDirectory.resolvingSymlinksInPath().path).appending(path: "flash-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        func local(_ command: String...) async throws { _ = try await Shell.run(command, at: Place("/")) }
        func write(_ text: String, _ path: String) throws { try text.write(to: root.appending(path: path), atomically: true, encoding: .utf8) }

        // The server
        let port = Int.random(in: 20000..<50000), host = "flashtest\(port)"
        for key in ["server", "client"] { try await local("/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root.appending(path: key).path) }
        try write("Port \(port)\nListenAddress 127.0.0.1\nHostKey \(root.path)/server\nAuthorizedKeysFile \(root.path)/client.pub\nPidFile none\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n", "sshd")
        try write("Host \(host)\n  HostName 127.0.0.1\n  Port \(port)\n  IdentityFile \(root.path)/client\n  IdentitiesOnly yes\n  UserKnownHostsFile \(root.path)/known\n", "config")
        let server = Process()
        server.executableURL = URL(filePath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-f", root.appending(path: "sshd").path, "-E", root.appending(path: "log").path]
        try server.run()
        defer { server.terminate() }
        setenv("FLASH_SSH_CONFIG", root.appending(path: "config").path, 1)
        defer { unsetenv("FLASH_SSH_CONFIG") }
        for _ in 0..<50 where Tunnels.isFree(port) { try await Task.sleep(for: .milliseconds(50)) }

        // An unknown host key is refused, never accepted on the user's behalf.
        do {
            _ = try await Shell.run(["true"], at: Place("/", on: host))
            Issue.record("Trusted an unknown host key")
        } catch { #expect(error.localizedDescription.contains("didn’t let Flash in")) }
        let key = try String(contentsOf: root.appending(path: "server.pub"), encoding: .utf8).split(separator: " ")
        try write("[127.0.0.1]:\(port) \(key[0]) \(key[1])\n", "known")

        // A repository with a worktree whose path needs quoting
        let main = Place(root.path + "/it's main", on: host), side = root.path + "/side tree"
        try await local("/usr/bin/git", "init", "-q", "-b", "main", main.path)
        try write(".env\n", "it's main/.gitignore")
        for command in [["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-qm", "Start"], ["worktree", "add", "-q", "-b", "side", side]] {
            _ = try await Git.run(command, in: main)
        }
        #expect(try await Git.mainFolder(of: Place(side, on: host)) == main)
        let worktree = try #require(try await Git.worktrees(in: main).last)
        #expect(worktree.host == host && worktree.path == side && worktree.id == "ssh://\(host)\(side)")

        // More at once than one connection allows
        try await withThrowingTaskGroup(of: String.self) { group in
            for number in 0..<30 { group.addTask { try await Shell.run(["echo", "\(number)"], at: main) } }
            for try await _ in group {}
        }

        // A server running in the worktree
        try write("<p>hi", "side tree/index.html")
        let web = Process(), webPort = port + 1
        web.executableURL = URL(filePath: "/usr/bin/python3")
        web.arguments = ["-m", "http.server", String(webPort), "--bind", "127.0.0.1"]
        web.currentDirectoryURL = URL(filePath: side)
        web.standardError = FileHandle.nullDevice
        web.standardOutput = FileHandle.nullDevice
        try web.run()
        defer { web.terminate() }
        for _ in 0..<100 where Tunnels.isFree(webPort) { try await Task.sleep(for: .milliseconds(100)) }
        let sampler = RemoteSampler()
        let running = try #require(try await sampler.sample(worktrees: [main.path, side], on: host)[side]?.first { !$0.ports.isEmpty })
        #expect(running.name == "http.server" && running.ports == [webPort] && running.memory > 1_000_000)
        #expect(abs(running.id.started.timeIntervalSinceNow) < 60)
        let again = try #require(try await sampler.sample(worktrees: [main.path, side], on: host)[side]?.first { !$0.ports.isEmpty })
        #expect(again.id == running.id)
        guard case .time = await Remote.measure(port: webPort, on: host) else { Issue.record("No response time"); return }

        // A tunnel picks another port here, since this "other machine" already uses the same one.
        let tunnels = Tunnels(), endpoint = Endpoint(host: host, port: webPort)
        let tunnelPort = try await tunnels.open(endpoint)
        #expect(tunnelPort != webPort)
        let (page, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(tunnelPort)/")!)
        #expect(String(decoding: page, as: UTF8.self) == "<p>hi")
        tunnels.close(endpoint)
        try await Task.sleep(for: .milliseconds(500))
        await #expect(throws: URLError.self) { try await URLSession(configuration: .ephemeral).data(from: URL(string: "http://127.0.0.1:\(tunnelPort)/")!) }

        try await sampler.stop([running.id], on: host, waits: true)
        #expect(!web.isRunning)

        // Discarding and deleting
        try write("SECRET", "side tree/.env")
        #expect(try await Git.changes(in: worktree) == 1)
        try await Git.discard(try await Git.changedFiles(in: worktree), in: worktree)
        #expect(try await Git.changes(in: worktree) == 0 && files.fileExists(atPath: side + "/.env"))
        #expect(try #require(await DiskUsage.size(of: worktree.place)) > 0)
        #expect(await Git.history(of: worktree, trunk: "main", project: main).ahead == 0)
        try await Git.remove(worktree, force: false, project: main)
        #expect(!files.fileExists(atPath: side))
        _ = try? await Shell.run(SSH.command([], on: host).dropLast() + ["-O", "exit"], at: Place("/"))
    }
}
