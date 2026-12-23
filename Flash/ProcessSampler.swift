import Darwin
import Foundation

struct RunningProcess: Identifiable, Hashable, Sendable {
    /// A pid alone can be reused, so identity includes the start time.
    struct ID: Hashable, Sendable {
        let pid: pid_t
        let started: Date
    }

    enum Kind: Int, Sendable { case server, agent, task, shell }

    let id: ID
    let name: String
    let command: String
    let kind: Kind
    let ports: [Int]
    /// Percent of one core, as in Activity Monitor.
    let cpu: Double
    let memory: UInt64
    /// The app this was launched from, such as a terminal or editor. Nil once it is detached from one.
    let hostApp: String?
}

/// Reads running processes from the kernel and assigns each to the worktree it is working in.
actor ProcessSampler {
    private var previousCPU: [RunningProcess.ID: UInt64] = [:]
    private var previousTime = DispatchTime.now().uptimeNanoseconds

    func sample(worktrees: [String]) -> [String: [RunningProcess]] {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(max(now - previousTime, 1))
        let entries = Kernel.processes()
        let byPID = Dictionary(entries.map { ($0.pid, $0) }, uniquingKeysWith: { $1 })
        let ownPID = getpid()
        var cpuTimes: [RunningProcess.ID: UInt64] = [:]
        var result: [String: [RunningProcess]] = [:]

        for entry in entries where entry.uid == getuid() {
            guard let directory = Kernel.workingDirectory(of: entry.pid),
                  let worktree = Self.owner(of: directory, among: worktrees),
                  let usage = Kernel.usage(of: entry.pid),
                  // Flash's own git commands work inside worktrees too.
                  !Self.lineage(of: entry, in: byPID).contains(where: { $0.pid == ownPID }) else { continue }

            let id = RunningProcess.ID(pid: entry.pid, started: entry.started)
            cpuTimes[id] = usage.cpu
            let cpu = previousCPU[id].map { Double(usage.cpu - min($0, usage.cpu)) / elapsed * 100 } ?? 0
            let arguments = Kernel.arguments(of: entry.pid)
            let name = Self.displayName(arguments: arguments, fallback: entry.name)
            let ports = Kernel.listeningPorts(of: entry.pid)

            result[worktree, default: []].append(RunningProcess(
                id: id,
                name: name,
                command: arguments.isEmpty ? entry.name : arguments.joined(separator: " "),
                kind: Self.kind(name: name, ports: ports),
                ports: ports,
                cpu: cpu,
                memory: usage.memory,
                hostApp: Self.hostApp(of: entry, in: byPID)
            ))
        }

        previousCPU = cpuTimes
        previousTime = now
        return result.mapValues(Self.sorted)
    }

    /// What best explains a busy worktree comes first.
    static func sorted(_ processes: [RunningProcess]) -> [RunningProcess] {
        processes.sorted { ($0.kind.rawValue, -$0.cpu, $0.id.pid) < ($1.kind.rawValue, -$1.cpu, $1.id.pid) }
    }

    /// Asks a process to quit, unless its pid now belongs to something else.
    static func stop(_ id: RunningProcess.ID) -> Bool {
        guard isRunning(id) else { return true }
        return kill(id.pid, SIGTERM) == 0
    }

    static func isRunning(_ id: RunningProcess.ID) -> Bool {
        Kernel.processes().contains { $0.pid == id.pid && $0.started == id.started }
    }

    /// Worktrees are often nested inside the main checkout, so the deepest match wins.
    static func owner(of directory: String, among worktrees: [String]) -> String? {
        worktrees
            .filter { directory == $0 || directory.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
    }

    static func displayName(arguments: [String], fallback: String) -> String {
        guard let first = arguments.first, !first.isEmpty else { return fallback }
        // Some servers replace their arguments with a status line, such as "puma 6.4 (tcp://0.0.0.0:3000) [shop]".
        let words = first.split(separator: " ")
        if words.count > 1, !words[0].contains("/") { return words[0].trimmingCharacters(in: .punctuationCharacters) }

        func base(_ path: String) -> String { (path as NSString).lastPathComponent }
        var name = base(first)
        if name.hasPrefix(fallback + " ") { return fallback } // The same, after a full path: "/opt/bin/redis-server *:6379".
        if name.hasPrefix("-") { name.removeFirst() } // Login shells.

        let interpreters = ["node", "bun", "deno", "python", "python3", "Python", "ruby"]
        guard interpreters.contains(name) else { return name }
        let rest = arguments.dropFirst()
        if let flag = rest.firstIndex(of: "-m"), flag + 1 < arguments.count { return arguments[flag + 1] }
        guard let script = rest.first(where: { !$0.hasPrefix("-") }) else { return name }
        let trimmed = base(script).replacing(/\.(js|mjs|cjs|ts|py|rb)$/, with: "")
        // "vite/bin/index.js" says nothing; the package it came from does.
        if ["index", "cli", "main", "bin"].contains(trimmed),
           let package = script.firstMatch(of: /node_modules\/((?:@[^\/]+\/)?[^\/]+)\/(?!.*node_modules)/) {
            return String(package.1)
        }
        return trimmed.isEmpty ? name : trimmed
    }

    static func kind(name: String, ports: [Int]) -> RunningProcess.Kind {
        if ["claude", "codex", "opencode", "gemini", "aider", "cursor-agent", "amp"].contains(name) { return .agent }
        if !ports.isEmpty { return .server }
        if ["zsh", "bash", "fish", "sh", "login", "tmux"].contains(name) { return .shell }
        return .task
    }

    /// The process and its ancestors, nearest first.
    private static func lineage(of entry: Kernel.Entry, in processes: [pid_t: Kernel.Entry]) -> [Kernel.Entry] {
        var result = [entry]
        while let parent = processes[result[result.count - 1].parent], parent.pid > 1, !result.contains(where: { $0.pid == parent.pid }) {
            result.append(parent)
        }
        return result
    }

    private static func hostApp(of entry: Kernel.Entry, in processes: [pid_t: Kernel.Entry]) -> String? {
        // The outermost app wins, so helpers bundled inside an app resolve to the app itself.
        lineage(of: entry, in: processes).reversed().lazy.compactMap { Kernel.executable(of: $0.pid).flatMap(appBundle) }.first
    }

    static func appBundle(containing executable: String) -> String? {
        // Command line tools such as git and python live inside Xcode without running in it.
        guard !executable.contains(".app/Contents/Developer/"), let end = executable.range(of: ".app/") else { return nil }
        return String(executable[..<executable.index(before: end.upperBound)])
    }
}

/// Thin wrappers over sysctl and libproc.
private enum Kernel {
    struct Entry {
        let pid: pid_t
        let parent: pid_t
        let uid: uid_t
        let name: String
        let started: Date
    }

    static func processes() -> [Entry] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        size += 64 * MemoryLayout<kinfo_proc>.stride // Room for processes that start between the two calls.
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        size = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }

        return buffer.prefix(size / MemoryLayout<kinfo_proc>.stride).map { info in
            let start = info.kp_proc.p_un.__p_starttime
            return Entry(
                pid: info.kp_proc.p_pid,
                parent: info.kp_eproc.e_ppid,
                uid: info.kp_eproc.e_ucred.cr_uid,
                name: string(from: info.kp_proc.p_comm),
                started: Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
            )
        }
    }

    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = string(from: info.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    static func executable(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    /// CPU time in nanoseconds, and memory as Activity Monitor reports it.
    static func usage(of pid: pid_t) -> (cpu: UInt64, memory: UInt64)? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        // These times are in Mach ticks, which are not nanoseconds on Apple silicon.
        let ticks = info.ri_user_time + info.ri_system_time
        return (ticks * UInt64(timebase.numer) / UInt64(timebase.denom), info.ri_phys_footprint)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func arguments(of pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }

        // Layout: argument count, executable path, NUL padding, arguments, then the environment (never read).
        let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while result.count < count, index < size {
            let end = buffer[index..<size].firstIndex(of: 0) ?? size
            result.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return result.filter { !$0.isEmpty }
    }

    static func listeningPorts(of pid: pid_t) -> [Int] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard used > 0 else { return [] }

        var ports: Set<Int> = []
        for descriptor in descriptors.prefix(Int(used) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP),
                  info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            let port = info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport
            ports.insert(Int(UInt16(truncatingIfNeeded: port).byteSwapped))
        }
        return ports.sorted()
    }

    /// Reads a fixed-size C character array, which Swift imports as a tuple.
    private static func string<T>(from tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
