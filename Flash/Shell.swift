import CryptoKit
import Foundation
import Synchronization

/// A folder on this Mac, or on another machine reached over SSH.
struct Place: Hashable, Sendable {
    /// What `ssh` connects to: a name from the SSH config, or `user@server:port`. Nil for this Mac.
    let host: String?
    let path: String

    init(_ path: String, on host: String? = nil) {
        self.path = path
        self.host = host
    }

    /// Reads back an `id`.
    init(id: String) {
        guard let rest = id.wholeMatch(of: /ssh:\/\/([^\/]+)(\/.*)/) else { self.init(id); return }
        self.init(String(rest.2), on: String(rest.1))
    }

    var id: String { host.map { "ssh://\($0)\(path)" } ?? path }
}

struct CommandError: LocalizedError {
    let message: String
    var isTimeout = false
    var needsSignIn = false
    static let timeout = CommandError(message: "The disk holding this folder isn’t responding.", isTimeout: true)
    var errorDescription: String? { message }
}

/// Runs commands here or over SSH.
enum Shell {
    /// Places where a command outlived its time limit and hasn't exited yet.
    private static let stalled = Mutex<Set<String>>([])

    /// Reads are limited in time, because a stuck disk can block a command in a way that even killing it won't end.
    /// Until such a process exits, further calls for its folder fail at once instead of piling up behind it.
    static func run(_ command: [String], at place: Place, environment: [String: String] = [:], timeout: TimeInterval? = 30) async throws -> String {
        guard !stalled.withLock({ $0.contains(place.id) }) else { throw CommandError.timeout }
        guard let host = place.host else { return try await start(command, at: place, environment: environment, timeout: timeout) }
        await SSH.gate.enter(host)
        do {
            let output = try await start(SSH.command(command, on: host), at: place, timeout: timeout)
            await SSH.gate.leave(host)
            return output
        } catch {
            await SSH.gate.leave(host)
            throw error
        }
    }

    private static func start(_ command: [String], at place: Place, environment: [String: String] = [:], timeout: TimeInterval?) async throws -> String {
        let process = Process()
        let isFinished = Mutex(false)
        return try await withCheckedThrowingContinuation { continuation in
            @Sendable func finish(_ result: Result<String, Error>) -> Bool {
                let isFirst = isFinished.withLock { finished in
                    defer { finished = true }
                    return !finished
                }
                if isFirst { continuation.resume(with: result) }
                return isFirst
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result { try runBlocking(process, command, environment, host: place.host) }
                if !finish(result) { stalled.withLock { _ = $0.remove(place.id) } }
            }
            guard let timeout else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                stalled.withLock { stalled in
                    guard finish(.failure(CommandError.timeout)) else { return }
                    stalled.insert(place.id)
                    if process.isRunning { process.terminate() }
                }
            }
        }
    }

    private static func runBlocking(_ process: Process, _ command: [String], _ environment: [String: String], host: String?) throws -> String {
        process.executableURL = URL(filePath: command[0])
        process.arguments = Array(command.dropFirst())
        if !environment.isEmpty { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        let output = Pipe(), errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()

        // Drain both pipes together, so neither can fill up and stall the command.
        nonisolated(unsafe) var errorData = Data()
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // 255 is how ssh reports its own failures, as opposed to the command's.
            if let host, process.terminationStatus == 255 { throw SSH.failure(message, host: host) }
            throw CommandError(message: message.isEmpty ? "The command exited with status \(process.terminationStatus)." : message)
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Quotes for any common shell, since the other machine's login shell reads the command first.
    static func quoted(_ word: String) -> String { "'" + word.replacing("'", with: "'\\''") + "'" }
}

/// Uses the system's ssh, so keys, agents and the user's own SSH config all apply.
enum SSH {
    /// Servers refuse more than about ten commands at a time on one connection.
    static let gate = Gate(limit: 6)

    actor Gate {
        private let limit: Int
        private var running: [String: Int] = [:]
        private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

        init(limit: Int) { self.limit = limit }

        func enter(_ host: String) async {
            if running[host, default: 0] < limit { running[host, default: 0] += 1; return }
            await withCheckedContinuation { waiting[host, default: []].append($0) }
        }

        func leave(_ host: String) {
            // A waiter takes over the place, so the count stays as it is.
            if waiting[host]?.isEmpty == false { waiting[host]!.removeFirst().resume() } else { running[host, default: 1] -= 1 }
        }
    }

    static func destination(_ host: String) -> String { "ssh://\(host)" }

    /// Unless `asks`, nothing can answer a prompt, so anything that needs one fails. That includes trusting a new host key.
    static func options(sharesConnection: Bool, asks: Bool = false) -> [String] {
        var options = ["BatchMode=\(asks ? "no" : "yes")", "ConnectTimeout=10", "ServerAliveInterval=10", "ServerAliveCountMax=2", "LogLevel=ERROR",
                       "RemoteCommand=none", "RequestTTY=no", "PermitLocalCommand=no", "ForwardAgent=no", "ForwardX11=no"]
        if !sharesConnection { options += ["ControlMaster=no", "ControlPath=none"] }
        // For running the tests against a throwaway server.
        let config = ProcessInfo.processInfo.environment["FLASH_SSH_CONFIG"].map { ["-F", $0] } ?? []
        return config + options.flatMap { ["-o", $0] }
    }

    /// Commands to a host share one connection, which closes a minute after the last of them.
    static func command(_ command: [String], on host: String, options extra: [String] = [], asks: Bool = false) -> [String] {
        let name = SHA256.hash(data: Data(host.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let folder = URL.cachesDirectory.appending(path: "app.flash.mac")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Socket paths can't be much over 100 bytes, so this one is kept short.
        let socket = folder.appending(path: name).path(percentEncoded: false)
        return ["/usr/bin/ssh"] + options(sharesConnection: true, asks: asks) + extra
            + ["-o", "ControlMaster=auto", "-o", "ControlPath=\"\(socket)\"", "-o", "ControlPersist=60", "-o", "ClearAllForwardings=yes"]
            + [destination(host), command.map(Shell.quoted).joined(separator: " ")]
    }

    static func failure(_ message: String, host: String) -> CommandError {
        if message.contains("IDENTIFICATION HAS CHANGED") {
            return CommandError(message: "\(host) isn’t the machine this Mac connected to before. It may have been reinstalled, or something may be posing as it. If you expected this, run ssh-keygen -R with its address in a terminal, then try again.")
        }
        // Each of these is ssh wanting an answer from someone, which `SignIn` can get.
        if ["Host key verification failed", "Permission denied", "passphrase", "Too many authentication"].contains(where: { message.contains($0) }) {
            return CommandError(message: "\(host) needs you to sign in.", needsSignIn: true)
        }
        return CommandError(message: "Can’t reach \(host).\(message.split(separator: "\n").last.map { "\n\($0)" } ?? "")")
    }

    /// What ssh makes of the user's config for this server, by lowercase option name.
    static func settings(for host: String) async -> [String: [String]] {
        let output = try? await Shell.run(["/usr/bin/ssh", "-G"] + options(sharesConnection: false) + [destination(host)], at: Place("/"))
        return (output ?? "").split(separator: "\n").reduce(into: [:]) { settings, line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2 { settings[parts[0], default: []].append(parts[1]) }
        }
    }

    /// Names in the user's SSH config that stand for one machine rather than a pattern.
    static func knownHosts(in config: URL = .homeDirectory.appending(path: ".ssh/config"), depth: Int = 0) -> [String] {
        guard depth < 4, let text = try? String(contentsOf: config, encoding: .utf8) else { return [] }
        var hosts: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map { $0.trimmingCharacters(in: ["\""]) }
            switch words.first?.lowercased() {
            case "host":
                hosts += words.dropFirst().filter { !$0.contains(where: { "*?!/".contains($0) }) }
            case "include":
                for path in words.dropFirst() where !path.contains("*") {
                    let expanded = (path as NSString).expandingTildeInPath
                    let base = URL.homeDirectory.appending(path: ".ssh", directoryHint: .isDirectory)
                    hosts += knownHosts(in: URL(filePath: expanded, relativeTo: base), depth: depth + 1)
                }
            default: break
            }
        }
        return hosts.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Reads what someone would type after `ssh` or `scp`: "me@server", "ssh me@server", "ssh://server:2222" or "server:~/code/app".
    static func parse(_ text: String) -> (host: String, path: String?)? {
        var text = text.trimmingCharacters(in: .whitespaces)
        for prefix in ["ssh://", "ssh "] where text.hasPrefix(prefix) { text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
        guard let match = text.wholeMatch(of: /((?:[^\s\/:@]+@)?[A-Za-z0-9_][\w.\-]*(?::\d+)?)(?::?([\/~].*))?/) else { return nil }
        return (String(match.1), match.2.map(String.init))
    }
}
