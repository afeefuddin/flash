import Charts
import SwiftUI

struct DetailPage: View {
    let store: Store
    let worktree: Worktree
    let trunk: String
    @Binding var page: Page?

    /// Stopping takes a second click on the same row, since a dialog would close the panel.
    @State private var confirming: RunningProcess.ID?
    /// A scroll view has no height of its own, and the panel should be no taller than what's in it.
    @State private var contentHeight: CGFloat = 320

    var body: some View {
        let activity = store.activity(of: worktree)
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if activity.state != .idle {
                        VStack(spacing: 10) {
                            speed(activity)
                            chart(activity.history)
                        }
                    }
                    if !activity.processes.isEmpty {
                        section("Running") {
                            ForEach(activity.processes) { process in processRow(process) }
                        }
                    }
                    if let status = store.statuses[worktree.id], !worktree.isMissing { git(status) }
                    if worktree.isMissing { Text("This folder is missing.").foregroundStyle(Color.caution) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
            }
            .frame(height: min(contentHeight, 480))
            footer
        }
    }

    private func speed(_ activity: Activity) -> some View {
        HStack(alignment: .top, spacing: 0) {
            figure("CPU") { Text(Format.cpu(activity.cpu)) }
            figure("Memory") { Text(Format.bytes(activity.memory)) }
            if let port = activity.ports.first {
                figure("Response") {
                    HStack(spacing: 6) {
                        ResponseLabel(response: store.responses[Endpoint(host: worktree.host, port: port)])
                        Button("Measure Again", systemImage: "arrow.clockwise") { activity.ports.forEach { store.measure(Endpoint(host: worktree.host, port: $0)) } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).font(.callout).help("Measure again")
                    }
                }
            }
        }
    }

    private func figure(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            value().font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }

    private func git(_ status: GitStatus) -> some View {
        section("Git") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 7) {
                fact("Uncommitted") {
                    if let changes = status.changes {
                        Text(changes == 0 ? "Clean" : Format.count(changes, "change")).foregroundStyle(changes == 0 ? Color.primary : .caution)
                    } else {
                        Text(status.isUnresponsive ? "Disk not responding" : "Checking…").foregroundStyle(.secondary)
                    }
                }
                if let ahead = status.ahead, let behind = status.behind {
                    fact(trunk) { Text(ahead == 0 && behind == 0 ? "Up to date" : "\(Format.count(ahead, "commit")) ahead, \(behind) behind") }
                }
                if let lines = status.lines, lines != LineChanges() { fact("Lines changed") { LineChangesLabel(lines: lines) } }
                if let committed = status.committed {
                    fact("Last commit") {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status.subject).lineLimit(2).textSelection(.enabled)
                            Text(Format.ago(committed)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func fact(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).lineLimit(1)
            value().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button("Back", systemImage: "chevron.left") { page = nil }
                .labelStyle(.iconOnly)
                .keyboardShortcut(.cancelAction)
                .help("Back")
            VStack(alignment: .leading, spacing: 1) {
                Text(worktree.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(worktree.host.map { "\($0):\(worktree.path)" } ?? (worktree.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(worktree.path)
            }
            Spacer()
        }
        .padding(12)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var footer: some View {
        HStack {
            if !worktree.isMissing { Menu("Open In") { OpenMenuItems(place: worktree.place) }.fixedSize() }
            Spacer()
            if (store.statuses[worktree.id]?.changes ?? 0) > 0 { Button("Discard Changes…") { page = .discard(worktree) } }
            if !worktree.isMain {
                Button("Delete Worktree…", role: .destructive) { page = .delete(candidates: [worktree], preselectsSafeOnes: false) }
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Divider() }
    }

    private func chart(_ history: [Double]) -> some View {
        Chart(Array(history.enumerated()), id: \.offset) { index, value in
            let seconds = -Double(history.count - 1 - index) * 2
            AreaMark(x: .value("Seconds", seconds), y: .value("CPU", value))
                .foregroundStyle(.linearGradient(colors: [.live.opacity(0.35), .live.opacity(0.03)], startPoint: .top, endPoint: .bottom))
            LineMark(x: .value("Seconds", seconds), y: .value("CPU", value))
                .foregroundStyle(Color.live)
        }
        .chartXScale(domain: -120...0)
        .chartYScale(domain: 0...max(25, (history.max() ?? 0) * 1.1))
        .chartXAxis {
            AxisMarks(values: [-120, -60, 0]) { mark in
                AxisGridLine()
                AxisValueLabel(anchor: mark.index == 0 ? .topLeading : mark.index == 2 ? .topTrailing : .top) {
                    Text(["2 min ago", "1 min ago", "Now"][mark.index])
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { mark in
                AxisGridLine()
                AxisValueLabel { if let value = mark.as(Double.self) { Text(Format.cpu(value)) } }
            }
        }
        .frame(height: 84)
        .accessibilityLabel("CPU over the last two minutes")
    }

    private func processRow(_ process: RunningProcess) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(process.name).lineLimit(1)
                    ForEach(process.ports, id: \.self) { PortLink(endpoint: Endpoint(host: worktree.host, port: $0)) }
                }
                HStack(spacing: 6) {
                    if worktree.host == nil { HostLabel(app: process.hostApp) }
                    Text("for \(Text(process.id.started, style: .relative))")
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Format.cpu(process.cpu))
                Text(Format.bytes(process.memory)).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            if confirming == process.id {
                Button("Stop Now", role: .destructive) {
                    Task { await store.stop(process, in: worktree) }
                    confirming = nil
                }
                .foregroundStyle(Color.slow)
            } else {
                Button("Stop") { confirming = process.id }.accessibilityLabel("Stop \(process.name)")
            }
        }
        .help("\(process.command)\nPID \(process.id.pid)")
    }
}
