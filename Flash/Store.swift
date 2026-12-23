import AppKit
import Observation
import ServiceManagement

struct Project: Identifiable, Hashable {
    /// The main checkout, or the repository itself when it is bare.
    let place: Place
    var path: String { place.path }
    var host: String? { place.host }
    var id: String { place.id }
    var name: String { (path as NSString).lastPathComponent }
}

struct Activity {
    enum State { case idle, active, serving }

    static let historyLength = 60

    var processes: [RunningProcess] = []
    /// CPU percent per sample, oldest first.
    var history: [Double] = []

    var cpu: Double { processes.reduce(0) { $0 + $1.cpu } }
    var memory: UInt64 { processes.reduce(0) { $0 + $1.memory } }
    var ports: [Int] { Set(processes.filter { $0.kind == .server }.flatMap(\.ports)).sorted() }
    /// An open shell on its own is not work.
    var state: State {
        if !ports.isEmpty { return .serving }
        return processes.contains { $0.kind != .shell } ? .active : .idle
    }
}

@MainActor @Observable
final class Store {
    static let sampleInterval = Duration.seconds(2)

    private(set) var projects: [Project]
    var selection: Project.ID?
    var alert: String?

    private(set) var worktrees: [Project.ID: [Worktree]] = [:]
    private(set) var trunks: [Project.ID: String] = [:]
    private(set) var failures: [Project.ID: String] = [:]
    private(set) var statuses: [Worktree.ID: GitStatus] = [:]
    private(set) var activities: [Worktree.ID: Activity] = [:]
    private(set) var responses: [Endpoint: Response] = [:]
    let tunnels = Tunnels()
    private(set) var opensAtLogin = false

    @ObservationIgnored private let sampler = ProcessSampler()
    @ObservationIgnored private let remoteSampler = RemoteSampler()
    @ObservationIgnored private var lastRemoteSample: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private let probe = ResponseProbe()
    @ObservationIgnored private var probing: Set<Endpoint> = []
    @ObservationIgnored private var statusChecks: [Worktree.ID: Task<Void, Never>] = [:]
    private static let projectsKey = "projects"

    init() {
        projects = (UserDefaults.standard.stringArray(forKey: Self.projectsKey) ?? []).map { Project(place: Place(id: $0)) }
        selection = projects.first?.id
    }

    // MARK: Projects

    var selectedProject: Project? { projects.first { $0.id == selection } }

    func activity(of worktree: Worktree) -> Activity { activities[worktree.id] ?? Activity() }

    /// Only this Mac, which is watched all the time. Other machines are watched while the panel is open.
    var totalRunning: Int { projects.filter { $0.host == nil }.reduce(0) { $0 + runningCount(in: $1) } }

    var remoteHosts: Set<String> { Set(projects.compactMap(\.host)) }

    func runningCount(in project: Project) -> Int {
        (worktrees[project.id] ?? []).count { activity(of: $0).state != .idle }
    }

    func chooseProjects() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose one or more Git repositories."
        NSApp.activate()
        panel.begin { response in
            guard response == .OK else { return }
            Task { await self.add(panel.urls.map { Place($0.path(percentEncoded: false)) }) }
        }
    }

    /// Adds the repository each folder belongs to, whichever worktree or subfolder was chosen.
    @discardableResult
    func add(_ folders: [Place]) async -> Bool {
        var rejected: [String] = []
        for folder in folders {
            do {
                let project = Project(place: try await Git.mainFolder(of: folder))
                if !projects.contains(project) { projects.append(project) }
                selection = project.id
                await refreshWorktrees(of: project)
            } catch {
                rejected.append("\((folder.path as NSString).lastPathComponent): \(error.localizedDescription)")
            }
        }
        save()
        if !rejected.isEmpty { alert = rejected.joined(separator: "\n\n") }
        return rejected.isEmpty
    }

    /// Forgets a project. Nothing on disk is touched.
    func remove(_ project: Project) {
        projects.removeAll { $0 == project }
        worktrees[project.id] = nil
        if selection == project.id { selection = projects.first?.id }
        if let host = project.host, !remoteHosts.contains(host) { tunnels.closeAll(on: host) }
        save()
    }

    private func save() { UserDefaults.standard.set(projects.map(\.id), forKey: Self.projectsKey) }

    // MARK: Refreshing

    /// Runs for the life of the app, so the menu bar count and CPU history are current when the panel opens.
    func startWatching() {
        Task {
            while true {
                await sampleProcesses()
                try? await Task.sleep(for: Self.sampleInterval)
            }
        }
        Task {
            while true {
                for project in projects where project.host == nil { await refreshWorktrees(of: project) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Runs only while the panel is open: checking status reads the disk, and timing a server sends it a real request.
    func watchClosely(_ project: Project) async {
        while !Task.isCancelled {
            for endpoint in endpoints(in: worktrees[project.id] ?? []) where responses[endpoint] != .notHTTP { measure(endpoint) }
            await refresh(project)
            try? await Task.sleep(for: .seconds(20))
        }
    }

    private func sampleProcesses() async {
        let local = worktrees.values.joined().filter { $0.host == nil }
        apply(await sampler.sample(worktrees: local.map(\.path)), host: nil)
    }

    /// Runs only while the panel is open. Constant contact would keep a machine that sleeps when idle awake, which can cost money.
    func watchRemoteHosts() async {
        await withTaskGroup(of: Void.self) { group in
            for host in remoteHosts { group.addTask { await self.watch(host) } }
        }
    }

    private func watch(_ host: String) async {
        let clock = ContinuousClock()
        var nextList = clock.now
        while !Task.isCancelled {
            if clock.now >= nextList {
                for project in projects where project.host == host { await refreshWorktrees(of: project) }
                nextList = clock.now + .seconds(15)
            }
            let paths = worktrees.values.joined().filter { $0.host == host }.map(\.path)
            if !paths.isEmpty, let sample = try? await remoteSampler.sample(worktrees: paths, on: host) {
                // The panel was closed for a while, and a graph can't show a gap.
                if let last = lastRemoteSample[host], clock.now - last > .seconds(10) {
                    for id in activities.keys where Place(id: id).host == host { activities[id]?.history = [] }
                }
                lastRemoteSample[host] = clock.now
                apply(sample, host: host)
            }
            try? await Task.sleep(for: Self.sampleInterval)
        }
    }

    /// Replaces what is known about one machine's worktrees and forgets those that no longer exist.
    private func apply(_ sample: [String: [RunningProcess]], host: String?) {
        var updated: [Worktree.ID: Activity] = [:]
        for worktree in worktrees.values.joined() where updated[worktree.id] == nil {
            var activity = activities[worktree.id] ?? Activity()
            if worktree.host == host {
                activity.processes = sample[worktree.path] ?? []
                activity.history = (activity.history + [activity.cpu]).suffix(Activity.historyLength)
            }
            updated[worktree.id] = activity
        }
        activities = updated
        let current = Set(endpoints(in: worktrees.values.joined()))
        responses = responses.filter { current.contains($0.key) }
    }

    private func endpoints(in worktrees: some Sequence<Worktree>) -> [Endpoint] {
        worktrees.flatMap { worktree in activity(of: worktree).ports.map { Endpoint(host: worktree.host, port: $0) } }
    }

    func measure(_ endpoint: Endpoint) {
        guard probing.insert(endpoint).inserted else { return }
        Task {
            responses[endpoint] = if let host = endpoint.host {
                await Remote.measure(port: endpoint.port, on: host)
            } else {
                await probe.measure(port: endpoint.port)
            }
            probing.remove(endpoint)
        }
    }

    func launch(_ place: Place, with app: Launcher.Target) {
        do { try Launcher.open(place, with: app) } catch { alert = error.localizedDescription }
    }

    /// Opens a server in the browser, through a tunnel if it's on another machine.
    func open(_ endpoint: Endpoint) async {
        do {
            let port = try await tunnels.open(endpoint)
            NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!)
        } catch {
            alert = error.localizedDescription
        }
    }

    func refresh(_ project: Project) async {
        await refreshWorktrees(of: project)
        await refreshStatuses(of: project)
    }

    private func refreshWorktrees(of project: Project) async {
        do {
            let found = try await Git.worktrees(in: project.place)
            let trunk = await Git.trunk(in: project.place, worktrees: found)
            guard projects.contains(project) else { return }
            worktrees[project.id] = found
            trunks[project.id] = trunk
            failures[project.id] = nil
        } catch {
            guard projects.contains(project) else { return }
            worktrees[project.id] = []
            failures[project.id] = error.localizedDescription
        }
    }

    private func refreshStatuses(of project: Project) async {
        var pending = (worktrees[project.id] ?? []).filter { !$0.isMissing }.makeIterator()
        await withTaskGroup(of: Void.self) { group in
            func startNext() {
                guard let worktree = pending.next() else { return }
                group.addTask { await self.refreshStatus(of: worktree, in: project) }
            }
            for _ in 0..<4 { startNext() } // Projects can have dozens of worktrees; don't flood the disk.
            for await _ in group { startNext() }
        }
    }

    /// Joins a check already under way, so reopening the panel never doubles up on a slow disk.
    func refreshStatus(of worktree: Worktree, in project: Project) async {
        if let check = statusChecks[worktree.id] { return await check.value }
        let check = Task { await checkStatus(of: worktree, in: project) }
        statusChecks[worktree.id] = check
        await check.value
        statusChecks[worktree.id] = nil
    }

    private func checkStatus(of worktree: Worktree, in project: Project) async {
        let trunk = trunks[project.id] ?? "HEAD"
        var status = await Git.history(of: worktree, trunk: trunk, project: project.place)
        let committedLines = status.lines
        status.lines = statuses[worktree.id]?.lines ?? committedLines
        status.changes = statuses[worktree.id]?.changes
        status.isUnresponsive = statuses[worktree.id]?.isUnresponsive ?? false
        statuses[worktree.id] = status // Show what is known while the slow part runs.
        do {
            status.changes = try await Git.changes(in: worktree)
            status.isUnresponsive = false
            status.lines = (try? await Git.lineChanges(in: worktree, trunk: trunk)) ?? committedLines
        } catch {
            status.changes = nil
            status.isUnresponsive = (error as? CommandError)?.isTimeout ?? false
        }
        // Commit facts are lost when the repository was already stalled; keep the last known ones.
        if status.isUnresponsive, status.committed == nil, let known = statuses[worktree.id], known.committed != nil {
            status.committed = known.committed; status.subject = known.subject
            status.ahead = known.ahead; status.behind = known.behind
        }
        statuses[worktree.id] = status
    }

    // MARK: Opening at login

    // The system can take seconds to answer about login items, so it is never asked on the main thread.

    func refreshLoginItem() async {
        opensAtLogin = await Task.detached { SMAppService.mainApp.status == .enabled }.value
    }

    func setOpensAtLogin(_ isOn: Bool) async {
        opensAtLogin = isOn
        do {
            try await Task.detached { try isOn ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }.value
        } catch {
            alert = error.localizedDescription
        }
        await refreshLoginItem()
    }

    // MARK: Deleting and discarding

    /// Deletes worktrees using the statuses the user just confirmed.
    func delete(_ doomed: [Worktree], in project: Project, includingBranches: Bool) async {
        var problems: [String] = []
        for worktree in doomed {
            do {
                try await stopWork(in: worktree)
                // Force only past changes the user was shown. If new ones appeared since, Git refuses.
                try await Git.remove(worktree, force: (statuses[worktree.id]?.changes ?? 0) > 0, project: project.place)
                if includingBranches, let branch = worktree.branch {
                    try await Git.deleteBranch(branch, at: worktree.head, project: project.place)
                }
            } catch {
                problems.append("\(worktree.title): \(error.localizedDescription)")
            }
        }
        await refresh(project)
        if !problems.isEmpty { alert = problems.joined(separator: "\n\n") }
    }

    func discard(_ files: [FileChange], in worktree: Worktree, of project: Project) async {
        do {
            try await Git.discard(files, in: worktree)
        } catch {
            alert = "\(worktree.title): \(error.localizedDescription)"
        }
        await statusChecks[worktree.id]?.value // One already under way may have read the files before they changed.
        await refreshStatus(of: worktree, in: project)
    }

    /// Stops everything but shells, and gives it a moment to exit so it isn't writing files during the delete.
    private func stopWork(in worktree: Worktree) async throws {
        let running = activity(of: worktree).processes.filter { $0.kind != .shell }.map(\.id)
        if let host = worktree.host { return try await remoteSampler.stop(running, on: host, waits: true) }
        for id in running { _ = ProcessSampler.stop(id) }
        for _ in 0..<30 where running.contains(where: ProcessSampler.isRunning) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func stop(_ process: RunningProcess, in worktree: Worktree) async {
        do {
            if let host = worktree.host {
                try await remoteSampler.stop([process.id], on: host, waits: false)
            } else if !ProcessSampler.stop(process.id) {
                throw CommandError(message: String(cString: strerror(errno)) + ".")
            }
        } catch {
            alert = "Couldn’t stop \(process.name): \(error.localizedDescription)"
        }
    }
}
