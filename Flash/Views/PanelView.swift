import SwiftUI

/// What the panel shows in place of the map. Pages rather than sheets, which would close a menu bar panel.
enum Page {
    /// With a host, only signs in to it again.
    case addRemote(signInTo: String?)
    case detail(Worktree)
    case delete(candidates: [Worktree], preselectsSafeOnes: Bool)
    case discard(Worktree)
}

struct PanelView: View {
    let store: Store
    @State private var page: Page?

    var body: some View {
        VStack(spacing: 0) {
            if let alert = store.alert { banner(alert) }
            if case .addRemote(let host) = page {
                AddRemotePage(store: store, signInTo: host) { page = nil }
            } else if let project = store.selectedProject {
                switch page {
                case nil, .addRemote:
                    ProjectBar(store: store, page: $page)
                    MapPage(store: store, project: project, page: $page)
                    footer(project)
                case .detail(let worktree):
                    DetailPage(store: store, worktree: worktree, trunk: store.trunks[project.id] ?? "", page: $page)
                case .delete(let candidates, let preselects):
                    DeletePage(store: store, project: project, candidates: candidates, preselectsSafeOnes: preselects) { page = nil }
                case .discard(let worktree):
                    DiscardPage(store: store, project: project, worktree: worktree) { page = nil }
                }
            } else {
                empty
            }
        }
        .frame(width: 560)
        .environment(store)
        .task { await store.refreshLoginItem() }
        .task(id: store.selection) {
            if let project = store.selectedProject { await store.watchClosely(project) }
        }
        .task(id: store.remoteHosts) { await store.watchRemoteHosts() }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Projects", systemImage: "arrow.triangle.branch")
        } description: {
            Text("Add a Git repository to see its worktrees and what’s running in them.")
        } actions: {
            Button("Add Project…") { store.chooseProjects() }.buttonStyle(.borderedProminent)
            Button("Add from a Server…") { page = .addRemote(signInTo: nil) }
            Button("Quit Flash") { NSApp.terminate(nil) }.buttonStyle(.borderless)
        }
        .frame(height: 280)
    }

    private func banner(_ message: String) -> some View {
        HStack(alignment: .top) {
            Label(message, systemImage: "exclamationmark.triangle.fill").textSelection(.enabled)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { store.alert = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(12)
        .background(Color.caution.opacity(0.15))
    }

    private func footer(_ project: Project) -> some View {
        let all = store.worktrees[project.id] ?? []
        return HStack(spacing: 12) {
            Text(summary(all)).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer()
            Button("Clean Up…") { page = .delete(candidates: all.filter { !$0.isMain }, preselectsSafeOnes: true) }
                .disabled(all.allSatisfy(\.isMain))
                .help("Find and delete worktrees you’re finished with")
            Menu("More", systemImage: "ellipsis") {
                if project.host == nil { Button("Show Project in Finder") { Launcher.reveal(project.path) } }
                Button("Remove Project from Flash") { store.remove(project) }
                Divider()
                Toggle("Open at Login", isOn: Binding(
                    get: { store.opensAtLogin },
                    set: { isOn in Task { await store.setOpensAtLogin(isOn) } }
                ))
                Button("Quit Flash") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .labelStyle(.iconOnly)
            .controlSize(.large)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .top) { Divider() }
    }

    private func summary(_ worktrees: [Worktree]) -> String {
        let activities = worktrees.map(store.activity)
        let running = activities.count { $0.state != .idle }
        guard running > 0 else { return "\(Format.count(worktrees.count, "worktree")), none running" }
        let cpu = activities.reduce(0) { $0 + $1.cpu }, memory = activities.reduce(0) { $0 + $1.memory }
        return "\(running) of \(worktrees.count) running, \(Format.cpu(cpu)) CPU, \(Format.bytes(memory))"
    }
}

/// Every project with its running count, so activity elsewhere stays visible.
private struct ProjectBar: View {
    let store: Store
    @Binding var page: Page?

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(store.projects) { project in
                        let isSelected = project.id == store.selection
                        let running = store.runningCount(in: project)
                        Button { store.selection = project.id } label: {
                            HStack(spacing: 6) {
                                Text(project.name).fontWeight(isSelected ? .semibold : .regular)
                                if let host = project.host {
                                    Text(host).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
                                        .accessibilityLabel("on \(host)")
                                }
                                if running > 0 {
                                    HStack(spacing: 4) {
                                        Circle().fill(Color.live).frame(width: 6, height: 6)
                                        Text("\(running)").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                                    }
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("\(running) running")
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(.primary.opacity(isSelected ? 0.1 : 0), in: .capsule)
                            .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .help(project.id)
                    }
                }
            }
            .scrollIndicators(.never)
            Menu("Add Project", systemImage: "plus") {
                Button("Folder on This Mac…") { store.chooseProjects() }
                Button("Folder on a Server…") { page = .addRemote(signInTo: nil) }
            }
            .labelStyle(.iconOnly)
            .controlSize(.extraLarge)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add a project")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct MapPage: View {
    let store: Store
    let project: Project
    @Binding var page: Page?

    var body: some View {
        let layout = ForkLayout(worktrees: store.worktrees[project.id] ?? [], statuses: store.statuses)
        if let failure = store.failures[project.id] {
            ContentUnavailableView {
                Label(project.host.map { "Can’t Open This Project on \($0)" } ?? "Can’t Read This Project", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure.localizedDescription)
            } actions: {
                if let host = project.host, (failure as? CommandError)?.needsSignIn == true {
                    Button("Sign In…") { page = .addRemote(signInTo: host) }.buttonStyle(.borderedProminent)
                }
            }
            .frame(height: 240)
        } else if store.worktrees[project.id] == nil {
            ProgressView().frame(maxWidth: .infinity).frame(height: 240)
        } else if layout.worktrees.isEmpty {
            ContentUnavailableView("No Worktrees", systemImage: "arrow.triangle.branch").frame(height: 240)
        } else {
            let ceiling = max(25, layout.worktrees.flatMap { store.activity(of: $0).history }.max() ?? 0)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(layout.worktrees.filter(\.isMain)) { row($0, ceiling: ceiling) }
                    HStack(spacing: 10) {
                        Text(store.trunks[project.id] ?? "").font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                        Rectangle().fill(Color.mapLine.opacity(0.6)).frame(height: 1)
                    }
                    .padding(.leading, ForkLayout.width)
                    .padding(.trailing, 16)
                    .frame(height: ForkLayout.headerHeight)
                        .help("Worktrees are compared with this branch. Further left means further behind.")
                    ForEach(layout.worktrees.filter { !$0.isMain }) { row($0, ceiling: ceiling) }
                }
                .overlay(alignment: .topLeading) {
                    ForkMap(layout: layout, activities: store.activities).allowsHitTesting(false)
                }
                .padding(.bottom, 6)
            }
            .frame(height: min(layout.height + 6, 480))
        }
    }

    private func row(_ worktree: Worktree, ceiling: Double) -> some View {
        WorktreeRow(worktree: worktree, status: store.statuses[worktree.id], activity: store.activity(of: worktree),
                    responses: store.responses, trunk: store.trunks[project.id] ?? "", ceiling: ceiling, page: $page)
            .contextMenu { menu(worktree) }
    }

    @ViewBuilder private func menu(_ worktree: Worktree) -> some View {
        if !worktree.isMissing {
            OpenMenuItems(place: worktree.place)
            Divider()
            Button("Discard Changes…") { page = .discard(worktree) }.disabled(store.statuses[worktree.id]?.changes == 0)
        }
        if !worktree.isMain {
            Button("Delete Worktree…", role: .destructive) { page = .delete(candidates: [worktree], preselectsSafeOnes: false) }
        }
    }
}

private struct WorktreeRow: View {
    let worktree: Worktree
    let status: GitStatus?
    let activity: Activity
    let responses: [Endpoint: Response]
    let trunk: String
    let ceiling: Double
    @Binding var page: Page?
    @Environment(Store.self) private var store

    @State private var isHovered = false

    private var height: CGFloat { worktree.isMain ? ForkLayout.mainRowHeight : ForkLayout.rowHeight }
    private var isLive: Bool { activity.state != .idle }
    private var endpoint: Endpoint? { activity.ports.first.map { Endpoint(host: worktree.host, port: $0) } }

    /// The process that best explains why this worktree is busy.
    private var lead: RunningProcess? { activity.processes.first { $0.kind != .shell } }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(worktree.isMain ? "Main folder" : worktree.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        if worktree.isLocked {
                            Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Locked")
                        }
                    }
                    if worktree.isMain { Text(worktree.title).font(.callout).lineLimit(1).truncationMode(.middle) }
                    details.font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.leading, ForkLayout.width)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: height)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            // Outside the button, so the actions and links here stay clickable on their own.
            if isHovered {
                actions.frame(width: 80, alignment: .trailing)
            } else if isLive {
                Sparkline(values: activity.history, ceiling: ceiling).frame(width: 80, height: 24)
            }

            if isLive {
                speed.frame(width: 58, alignment: .trailing)
                location.frame(width: 84, alignment: .trailing)
            } else {
                Text(status?.committed.map(Format.ago) ?? "")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: isHovered ? 152 : nil, alignment: .trailing) // Keeps the actions in one column on every row.
                    .help("Last commit. Nothing is running here.")
            }
        }
        .padding(.trailing, 16)
        .contentShape(.rect)
        .onTapGesture(perform: open)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(.primary.opacity(isHovered ? 0.06 : 0))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
        }
        .onHover { isHovered = $0 }
        .help(tooltip)
    }

    private func open() { page = .detail(worktree) }

    private var tooltip: String {
        guard let behind = status?.behind else { return worktree.id }
        return "\(worktree.id)\n\(behind == 0 ? "Up to date with" : "\(Format.count(behind, "commit")) behind") \(trunk)"
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if !worktree.isMissing, let app = Launcher.preferred(for: worktree.place) {
                RowAction(title: "Open in \(app.name)") { store.launch(worktree.place, with: app) } icon: {
                    Image(nsImage: Launcher.icon(for: app.url.path)).resizable().frame(width: 16, height: 16)
                }
            }
            if (status?.changes ?? 0) > 0 {
                RowAction(title: "Discard changes…") { page = .discard(worktree) } icon: { Image(systemName: "arrow.uturn.backward") }
            }
            if !worktree.isMain {
                RowAction(title: "Delete worktree…") { page = .delete(candidates: [worktree], preselectsSafeOnes: false) } icon: {
                    Image(systemName: "trash")
                }
            }
        }
    }

    @ViewBuilder private var details: some View {
        if worktree.isMissing {
            Text("Folder is missing").foregroundStyle(Color.caution)
        } else if let status {
            HStack(spacing: 7) {
                if let lines = status.lines, lines != LineChanges() { LineChangesLabel(lines: lines) }
                if status.isUnresponsive {
                    Text("Disk not responding").foregroundStyle(Color.caution)
                } else if let changes = status.changes, changes > 0 {
                    Text((worktree.isMain ? "Dirty, " : "") + Format.count(changes, "change")).foregroundStyle(Color.caution)
                } else if worktree.isMain, status.changes == 0 {
                    Text("Clean").foregroundStyle(Color.live)
                } else if status.changes == 0, status.lines == nil || status.lines == LineChanges() {
                    Text("No changes")
                }
            }
            .monospacedDigit()
        } else {
            Text(worktree.folder)
        }
    }

    private var speed: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(Format.cpu(activity.cpu)).font(.callout.weight(.medium)).help("CPU")
            Text(Format.bytes(activity.memory)).font(.caption).foregroundStyle(.secondary).help("Memory")
        }
        .monospacedDigit()
        .lineLimit(1)
    }

    /// Right-aligned, so an app icon never pushes the ports out of line.
    @ViewBuilder private var location: some View {
        if let lead {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 5) {
                    if let app = lead.hostApp { AppIcon(path: app) }
                    if let endpoint { PortLink(endpoint: endpoint) } else { Text(lead.name).font(.callout.weight(.medium)) }
                }
                Group {
                    if let endpoint {
                        ResponseLabel(response: responses[endpoint]).foregroundStyle(.secondary).help("Time to answer a request")
                    } else {
                        Text(lead.hostApp.map(Format.appName) ?? worktree.host ?? "Background").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .monospacedDigit()
            }
            .lineLimit(1)
        }
    }
}

private struct RowAction<Icon: View>: View {
    let title: String
    let action: () -> Void
    @ViewBuilder let icon: Icon

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            icon
                .frame(width: 25, height: 25)
                .background(.primary.opacity(isHovered ? 0.12 : 0), in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}
