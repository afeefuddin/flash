import Foundation
import Synchronization

/// A port on this Mac or on another machine.
struct Endpoint: Hashable, Sendable {
    let host: String?
    let port: Int
}

/// Things that need a different approach on another machine. Nothing is installed there: small scripts run and exit.
enum Remote {
    private static func script(_ text: String, _ arguments: [String], on host: String, timeout: TimeInterval? = 30) async throws -> String {
        // The script's own name marks it as Flash's, and the id keeps a stuck script from blocking git in a folder.
        try await Shell.run(["sh", "-c", text, "flash"] + arguments, at: Place("", on: host), timeout: timeout)
    }

    /// Repositories in the home folder and where cloud machines usually keep them.
    static func repositories(on host: String) async throws -> [String] {
        try await script(#"""
            find "$HOME" /workspace /workspaces -maxdepth 5 \
                -type d \( -name node_modules -o -name Library -o -name '.?*' \) ! -name .git -prune \
                -o -name .git -type d -prune -print 2>/dev/null
            exit 0
            """#, [], on: host)
            .split(separator: "\n").map { String($0.dropLast("/.git".count)) }.sorted()
    }

    /// The same question `ResponseProbe` asks, but asked on the machine itself, so the network between isn't counted.
    static func measure(port: Int, on host: String) async -> Response? {
        let output = try? await script(#"""
            curl -s -I -o /dev/null -m 10 -w '%{time_total}' "http://localhost:$1/"
            echo " $?"
            """#, [String(port)], on: host)
        let fields = output?.split(whereSeparator: \.isWhitespace) ?? []
        guard let code = fields.last.flatMap({ Int($0) }), code != 127 else { return nil }
        if code == 28 { return .timedOut }
        guard code == 0, let seconds = fields.first.flatMap({ Double($0) }) else { return .notHTTP }
        return .time(.seconds(seconds))
    }

    static func size(of path: String, on host: String) async -> Int64? {
        // du exits with an error over a single unreadable file, though its total is still good.
        let output = try? await script(#"du -sk "$1" 2>/dev/null; exit 0"#, [path], on: host, timeout: 120)
        return output?.split(whereSeparator: \.isWhitespace).first.flatMap { Int64($0) }.map { $0 * 1024 }
    }

    /// Lists what runs inside the given folders. Linux is read from /proc, anything else with ps and lsof.
    static let sampleScript = #"""
        within() {
            for tree in "$@"; do case "$dir/" in ("$tree"/*) echo "$pid $dir"; break;; esac; done
        }
        each() { for pid in $pids; do echo "$pid/$1"; done; }
        if [ -r /proc/stat ]; then
            cd /proc
            echo "@@clock"; getconf CLK_TCK; getconf PAGESIZE; awk '/^btime/ { print $2 }' stat
            found=$(ls -l [0-9]*/cwd 2>/dev/null | while IFS= read -r line; do
                dir=${line#*/cwd -> }; pid=${line%%/cwd -> *}; pid=${pid##* }; within "$@"
            done)
            pids=$(echo "$found" | cut -d ' ' -f 1)
            [ -n "$pids" ] || exit 0
            echo "@@cwd"; echo "$found"
            echo "@@stat"; cat $(each stat) 2>/dev/null
            echo "@@listen"; awk '$4 == "0A" { split($2, a, ":"); print $10, a[2] }' net/tcp net/tcp6 2>/dev/null
            echo "@@sockets"; ls -l $(each fd) self/fd 2>/dev/null | grep -E '/fd:$|socket:'
            echo "@@arguments"; head -c 2048 /dev/null $(each cmdline) 2>/dev/null
        else
            export LC_ALL=C TZ=UTC
            found=$(lsof -a -u "$(id -u)" -d cwd -Fpn 2>/dev/null | while IFS= read -r line; do
                case $line in (p*) pid=${line#p};; (n*) dir=${line#n}; within "$@";; esac
            done)
            pids=$(echo "$found" | cut -d ' ' -f 1 | tr '\n' ',')
            pids=${pids%,}
            [ -n "$pids" ] || exit 0
            echo "@@cwd"; echo "$found"
            echo "@@ps"; ps -ww -o pid=,lstart=,time=,rss=,command= -p "$pids"
            echo "@@lsof"; lsof -a -nP -p "$pids" -iTCP -sTCP:LISTEN -Fpn 2>/dev/null
        fi
        exit 0
        """#

    struct Found: Equatable {
        let pid: pid_t
        let directory: String
        /// When it started, exactly as the machine writes it. With the pid, this identifies the process there.
        var startStamp = ""
        var started = Date.distantPast
        var cpuSeconds = 0.0
        var memory: UInt64 = 0
        var name = ""
        var arguments: [String] = []
        var ports: [Int] = []
    }

    static func parse(_ output: String) -> [Found] {
        var sections: [String: String] = [:]
        for part in ("\n" + output).components(separatedBy: "\n@@").dropFirst() {
            let end = part.firstIndex(of: "\n") ?? part.endIndex
            sections[String(part[..<end])] = String(part[end...].dropFirst())
        }
        func lines(_ name: String) -> [Substring] { (sections[name] ?? "").split(separator: "\n") }

        var found: [pid_t: Found] = [:]
        for line in lines("cwd") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, let pid = pid_t(parts[0]) { found[pid] = Found(pid: pid, directory: String(parts[1])) }
        }

        // Linux
        let clock = lines("clock").compactMap { Double($0) }
        if clock.count == 3 {
            for line in lines("stat") {
                // The name is in brackets and may itself hold spaces and brackets, so everything is counted from the last one.
                guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"),
                      let pid = pid_t(line[..<open].trimmingCharacters(in: .whitespaces)) else { continue }
                let fields = line[close...].split(separator: " ").dropFirst().map(String.init)
                guard fields.count > 21, let user = Double(fields[11]), let system = Double(fields[12]),
                      let start = Double(fields[19]), let pages = Double(fields[21]) else { continue }
                found[pid]?.name = String(line[line.index(after: open)..<close])
                found[pid]?.cpuSeconds = (user + system) / clock[0]
                found[pid]?.startStamp = fields[19]
                found[pid]?.started = Date(timeIntervalSince1970: clock[2] + start / clock[0])
                found[pid]?.memory = UInt64(max(0, pages) * clock[1])
            }
            let listening = Dictionary(lines("listen").compactMap { line -> (Substring, Int)? in
                let parts = line.split(separator: " ")
                return parts.count == 2 ? Int(parts[1], radix: 16).map { (parts[0], $0) } : nil
            }, uniquingKeysWith: { first, _ in first })
            var owner: pid_t?
            for line in lines("sockets") {
                if let header = line.wholeMatch(of: /(\d+)\/fd:/) {
                    owner = pid_t(header.1)
                } else if line.hasSuffix("/fd:") {
                    owner = nil
                } else if let owner, let inode = line.firstMatch(of: /socket:\[(\d+)\]/), let port = listening[inode.1] {
                    found[owner]?.ports.append(port)
                }
            }
            let text = sections["arguments"] ?? ""
            let headers = text.matches(of: /==> (?:(\d+)\/cmdline|\/dev\/null) <==\n/)
            for (index, header) in headers.enumerated() {
                guard let pid = header.1.flatMap({ pid_t($0) }) else { continue }
                let end = index + 1 < headers.count ? headers[index + 1].range.lowerBound : text.endIndex
                found[pid]?.arguments = text[header.range.upperBound..<end].split(separator: "\0")
                    .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
            }
        }

        // macOS and other systems
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .gmt
        format.dateFormat = "MMM d HH:mm:ss yyyy"
        for line in lines("ps") {
            // pid, "Tue Dec 23 15:03:10 2026", CPU time, kilobytes, command
            let fields = line.split(separator: " ", maxSplits: 8).map(String.init)
            guard fields.count == 9, let pid = pid_t(fields[0]) else { continue }
            found[pid]?.startStamp = fields[1...5].joined(separator: " ")
            found[pid]?.started = format.date(from: fields[2...5].joined(separator: " ")) ?? .distantPast
            found[pid]?.cpuSeconds = fields[6].split(whereSeparator: { ":-".contains($0) }).reduce(0) { $0 * 60 + (Double($1) ?? 0) }
            found[pid]?.memory = (UInt64(fields[7]) ?? 0) * 1024
            found[pid]?.arguments = fields[8].split(separator: " ").map(String.init)
        }
        var owner: pid_t?
        for line in lines("lsof") {
            if line.hasPrefix("p") { owner = pid_t(line.dropFirst()) }
            if line.hasPrefix("n"), let owner, let port = line.split(separator: ":").last.flatMap({ Int($0) }) { found[owner]?.ports.append(port) }
        }
        return found.values.filter { !$0.startStamp.isEmpty }.sorted { $0.pid < $1.pid }
    }

    /// Asks processes to quit, skipping any whose pid now belongs to something else, and can wait up to 3 seconds for them to.
    static func stop(_ targets: [(pid: pid_t, startStamp: String)], on host: String, waits: Bool) async throws {
        _ = try await script(#"""
            waits=$1; shift
            started() {
                if [ -r /proc/stat ]; then sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d ' ' -f 20
                else echo $(LC_ALL=C TZ=UTC ps -o lstart= -p "$1"); fi
            }
            status=0; pids=
            while [ $# -gt 1 ]; do
                if [ "$(started "$1")" = "$2" ]; then kill -TERM "$1" && pids="$pids $1" || status=1; fi
                shift 2
            done
            tries=0
            while [ "$waits" = yes ] && [ $tries -lt 30 ] && [ -n "$pids" ] && kill -0 $pids 2>/dev/null; do sleep 0.1; tries=$((tries + 1)); done
            exit $status
            """#, [waits ? "yes" : "no"] + targets.flatMap { [String($0.pid), $0.startStamp] }, on: host)
    }
}

/// Turns what `Remote` finds into the same picture `ProcessSampler` gives of this Mac.
actor RemoteSampler {
    private struct Known {
        let id: RunningProcess.ID
        let startStamp: String
        var cpuSeconds: Double
    }

    private var known: [String: [pid_t: Known]] = [:]
    private var lastSample: [String: DispatchTime] = [:]

    func sample(worktrees: [String], on host: String) async throws -> [String: [RunningProcess]] {
        let output = try await Shell.run(["sh", "-c", Remote.sampleScript, "flash"] + worktrees, at: Place("", on: host))
        let now = DispatchTime.now()
        let elapsed = lastSample[host].map { Double(now.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9 }
        var current: [pid_t: Known] = [:]
        var result: [String: [RunningProcess]] = [:]

        for process in Remote.parse(output) {
            // Flash's own git commands work inside worktrees too.
            guard !process.arguments.starts(with: ["git", "-C"]),
                  let worktree = ProcessSampler.owner(of: process.directory, among: worktrees) else { continue }
            let previous = known[host]?[process.pid].flatMap { $0.startStamp == process.startStamp ? $0 : nil }
            // Kept from the first sighting: Linux works the date out from its clock, which can shift by a second.
            let id = previous?.id ?? RunningProcess.ID(pid: process.pid, started: process.started)
            current[process.pid] = Known(id: id, startStamp: process.startStamp, cpuSeconds: process.cpuSeconds)
            let cpu = if let previous, let elapsed, elapsed > 0 { max(0, process.cpuSeconds - previous.cpuSeconds) / elapsed * 100 } else { 0.0 }
            let name = ProcessSampler.displayName(arguments: process.arguments, fallback: process.name)
            let ports = Set(process.ports).sorted()
            result[worktree, default: []].append(RunningProcess(
                id: id, name: name, command: process.arguments.joined(separator: " "),
                kind: ProcessSampler.kind(name: name, ports: ports), ports: ports, cpu: cpu, memory: process.memory, hostApp: nil
            ))
        }
        known[host] = current
        lastSample[host] = now
        return result.mapValues(ProcessSampler.sorted)
    }

    func stop(_ ids: [RunningProcess.ID], on host: String, waits: Bool) async throws {
        let targets = ids.compactMap { id in known[host]?[id.pid].flatMap { $0.id == id ? (pid: id.pid, startStamp: $0.startStamp) : nil } }
        if !targets.isEmpty { try await Remote.stop(targets, on: host, waits: waits) }
    }
}

/// Makes a port on another machine reachable at localhost, which is what opening it in a browser needs.
@MainActor @Observable
final class Tunnels {
    private struct Tunnel {
        let process: Process
        /// Held open for as long as the tunnel is wanted. It closes with Flash, however Flash ends, and that ends the tunnel.
        let input: Pipe
        let localPort: Int
    }

    private var tunnels: [Endpoint: Tunnel] = [:]

    func localPort(for endpoint: Endpoint) -> Int? {
        tunnels[endpoint].flatMap { $0.process.isRunning ? $0.localPort : nil }
    }

    func open(_ endpoint: Endpoint) async throws -> Int {
        guard let host = endpoint.host else { return endpoint.port }
        if let port = localPort(for: endpoint) { return port }
        let localPort = Self.isFree(endpoint.port) ? endpoint.port : try Self.anyFreePort()
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/ssh")
        process.arguments = SSH.options(sharesConnection: false) + [
            "-o", "ExitOnForwardFailure=yes", "-L", "127.0.0.1:\(localPort):localhost:\(endpoint.port)",
            SSH.destination(host), "echo ready; exec cat > /dev/null",
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        tunnels[endpoint] = Tunnel(process: process, input: input, localPort: localPort)
        // ssh only runs the command once the port is forwarded.
        let isReady = await Task.detached { !output.fileHandleForReading.availableData.isEmpty }.value
        guard isReady else {
            close(endpoint)
            let message = await Task.detached { String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
            throw SSH.failure(message.trimmingCharacters(in: .whitespacesAndNewlines), host: host)
        }
        return localPort
    }

    func close(_ endpoint: Endpoint) {
        guard let tunnel = tunnels.removeValue(forKey: endpoint) else { return }
        try? tunnel.input.fileHandleForWriting.close()
        if tunnel.process.isRunning { tunnel.process.terminate() }
    }

    func closeAll(on host: String) {
        for endpoint in tunnels.keys where endpoint.host == host { close(endpoint) }
    }

    /// Checks both kinds of localhost, as a browser may try either.
    nonisolated static func isFree(_ port: Int) -> Bool { bound(AF_INET, port) != nil && bound(AF_INET6, port) != nil }

    nonisolated private static func anyFreePort() throws -> Int {
        for _ in 0..<20 { if let port = bound(AF_INET, 0), isFree(port) { return port } }
        throw CommandError(message: "No free port was found on this Mac.")
    }

    /// Briefly takes a port on localhost and returns its number, or nil if it's in use. Zero picks any free one.
    nonisolated private static func bound(_ family: Int32, _ port: Int) -> Int? {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        func attempt<Address>(_ address: Address, port: (Address) -> in_port_t) -> Int? {
            var address = address, length = socklen_t(MemoryLayout<Address>.size)
            let isBound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            return isBound ? Int(port(address).byteSwapped) : nil
        }
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).byteSwapped
            address.sin_addr.s_addr = INADDR_LOOPBACK.byteSwapped
            return attempt(address) { $0.sin_port }
        }
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(port).byteSwapped
        address.sin6_addr = in6addr_loopback
        return attempt(address) { $0.sin6_port }
    }
}
