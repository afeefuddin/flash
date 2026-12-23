import SwiftUI

/// Deletes one worktree or many. Always checks them again first, and states what would be lost.
struct DeletePage: View {
    let store: Store
    let project: Project
    let candidates: [Worktree]
    let preselectsSafeOnes: Bool
    let close: () -> Void

    @State private var chosen: Set<Worktree.ID> = []
    @State private var sizes: [Worktree.ID: Int64] = [:]
    @State private var deletesBranches = false
    @State private var checked: Set<Worktree.ID> = []
    @State private var isDeleting = false

    private var trunk: String { store.trunks[project.id] ?? "the main branch" }
    private var doomed: [Worktree] { candidates.filter { chosen.contains($0.id) } }
    private var freed: Int64 { doomed.reduce(0) { $0 + (sizes[$1.id] ?? 0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle(
                title: preselectsSafeOnes ? "Clean Up Worktrees" : "Delete “\(candidates[0].title)”?",
                subtitle: preselectsSafeOnes
                    ? "Worktrees that are idle, fully merged into \(trunk) and have no changes are already selected."
                    : "The folder is deleted from \(project.host ?? "your Mac"), not moved to the Trash."
            )

            List(candidates) { worktree in
                Toggle(isOn: Binding(get: { chosen.contains(worktree.id) }, set: { isOn in
                    if isOn { chosen.insert(worktree.id) } else { chosen.remove(worktree.id) }
                })) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(worktree.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            facts(worktree).font(.callout).lineLimit(1)
                        }
                        Spacer()
                        if let size = sizes[worktree.id] {
                            Text(Format.disk(size)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 4)
                }
                .disabled(!canDelete(worktree) || isDeleting)
                .padding(.vertical, 3)
                .help(worktree.path)
            }
            .cardList(height: min(CGFloat(candidates.count) * 47 + 20, 330))

            Toggle("Also delete \(candidates.count == 1 ? "the branch" : "their branches")", isOn: $deletesBranches)
                .disabled(isDeleting || doomed.allSatisfy { $0.branch == nil })

            VStack(alignment: .leading, spacing: 4) {
                ForEach(warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
                }
                Text("Ignored files such as .env and node_modules are deleted too.").foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                if isDeleting { ProgressView().controlSize(.small) }
                if freed > 0 { Text("Frees \(Format.disk(freed))").foregroundStyle(.secondary).monospacedDigit() }
                Spacer()
                Button("Cancel", role: .cancel) { close() }.keyboardShortcut(.cancelAction).disabled(isDeleting)
                Button(doomed.count > 1 ? "Delete \(doomed.count) Worktrees" : "Delete Worktree", role: .destructive) {
                    isDeleting = true
                    Task {
                        await store.delete(doomed, in: project, includingBranches: deletesBranches)
                        close()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.danger)
                .disabled(doomed.isEmpty || isDeleting)
            }
        }
        .padding(16)
        .task {
            // Each row unlocks as its own check finishes, so one slow disk doesn't hold up the rest.
            await withTaskGroup(of: Void.self) { group in
                for worktree in candidates {
                    group.addTask { await check(worktree) }
                }
            }
            for worktree in candidates where !worktree.isMissing && store.statuses[worktree.id]?.changes != nil {
                sizes[worktree.id] = await DiskUsage.size(of: worktree.place)
            }
        }
    }

    /// A worktree whose status couldn't be read might hold anything, so it can't be picked.
    private func canDelete(_ worktree: Worktree) -> Bool {
        checked.contains(worktree.id) && !worktree.isLocked && (worktree.isMissing || store.statuses[worktree.id]?.changes != nil)
    }

    private func check(_ worktree: Worktree) async {
        if !worktree.isMissing { await store.refreshStatus(of: worktree, in: project) }
        checked.insert(worktree.id)
        if preselectsSafeOnes ? isSafe(worktree) : canDelete(worktree) { chosen.insert(worktree.id) }
    }

    private func isSafe(_ worktree: Worktree) -> Bool {
        guard canDelete(worktree) else { return false }
        // Whether another machine's disk is merely unmounted can't be told from here.
        if worktree.isMissing { return worktree.host == nil && !isOnEjectedDisk(worktree) }
        let status = store.statuses[worktree.id]
        // Zero ahead and zero behind is more likely brand new than finished.
        return status?.changes == 0 && status?.ahead == 0 && (status?.behind ?? 0) > 0 && store.activity(of: worktree).state == .idle
    }

    private func isOnEjectedDisk(_ worktree: Worktree) -> Bool {
        let parts = worktree.path.split(separator: "/")
        return worktree.host == nil && parts.first == "Volumes" && parts.count > 1 && !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])")
    }

    @ViewBuilder private func facts(_ worktree: Worktree) -> some View {
        let status = store.statuses[worktree.id]
        if worktree.isLocked {
            Text("Locked in Git").foregroundStyle(.secondary)
        } else if worktree.isMissing {
            Text(isOnEjectedDisk(worktree) ? "On a disk that isn’t connected" : "Folder is already gone").foregroundStyle(.secondary)
        } else if !checked.contains(worktree.id) {
            Text("Checking…").foregroundStyle(.secondary)
        } else if let status, let changes = status.changes {
            let risks = [
                changes > 0 ? Format.count(changes, "uncommitted change") : nil,
                status.ahead.map { $0 > 0 ? "\(Format.count($0, "commit")) not in \(trunk)" : nil } ?? "Can’t compare with \(trunk)",
                store.activity(of: worktree).state != .idle ? "running" : nil,
            ].compactMap { $0 }
            if risks.isEmpty {
                Text(status.behind == 0 ? "No commits or changes yet" : "Merged, no changes").foregroundStyle(.secondary)
            } else {
                Text(risks.joined(separator: ", ")).foregroundStyle(Color.caution)
            }
        } else {
            Text(status?.isUnresponsive == true ? "Disk not responding, so it can’t be checked" : "Couldn’t check for changes").foregroundStyle(Color.caution)
        }
    }

    private var warnings: [String] {
        let present = doomed.filter { !$0.isMissing }
        let changes = present.reduce(0) { $0 + (store.statuses[$1.id]?.changes ?? 0) }
        // Commits on a branch survive the delete unless the branch goes with it.
        let commits = present.filter { deletesBranches || $0.branch == nil }.reduce(0) { $0 + (store.statuses[$1.id]?.ahead ?? 0) }
        let running = present.reduce(0) { $0 + store.activity(of: $1).processes.count { $0.kind != .shell } }
        return [
            changes > 0 ? "\(Format.count(changes, "uncommitted change")) will be lost for good." : nil,
            commits > 0 ? "\(Format.count(commits, "commit")) not in \(trunk) may be lost." : nil,
            running > 0 ? "\(Format.count(running, "running process", "running processes")) will be stopped." : nil,
        ].compactMap { $0 }
    }
}

/// Throws away uncommitted work after showing every file it would touch. The worktree itself stays.
struct DiscardPage: View {
    let store: Store
    let project: Project
    let worktree: Worktree
    let close: () -> Void

    @State private var files: [FileChange]?
    @State private var failure: String?
    @State private var isDiscarding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle(title: "Discard Changes?", subtitle: "\(worktree.title) goes back to its last commit. You can’t undo this.")

            if let failure {
                ContentUnavailableView("Can’t List Files", systemImage: "exclamationmark.triangle", description: Text(failure)).frame(height: 200)
            } else if let files, files.isEmpty {
                ContentUnavailableView("Nothing to Discard", systemImage: "checkmark.circle", description: Text("Every file matches the last commit."))
                    .frame(height: 200)
            } else if let files {
                List(files) { file in
                    HStack(spacing: 8) {
                        Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                        Spacer()
                        Text(outcome(file.kind)).foregroundStyle(file.kind == .new ? Color.caution : .secondary).fixedSize()
                    }
                    .font(.callout)
                }
                .cardList(height: min(CGFloat(files.count) * 24 + 20, 300))
            } else {
                ProgressView().frame(maxWidth: .infinity).frame(height: 200)
            }

            if files?.isEmpty == false {
                VStack(alignment: .leading, spacing: 4) {
                    if store.activity(of: worktree).state != .idle {
                        Label("Something is running here and may still be changing files.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.caution)
                    }
                    Text("Commits stay, and so do ignored files such as .env and node_modules.").foregroundStyle(.secondary)
                }
                .font(.callout)
            }

            HStack {
                if isDiscarding { ProgressView().controlSize(.small) }
                Spacer()
                Button(files?.isEmpty == true ? "Done" : "Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction).disabled(isDiscarding)
                if let files, !files.isEmpty {
                    Button("Discard \(Format.count(files.count, "File"))", role: .destructive) {
                        isDiscarding = true
                        Task {
                            await store.discard(files, in: worktree, of: project)
                            close()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.danger)
                    .disabled(isDiscarding)
                }
            }
        }
        .padding(16)
        .task {
            do { files = try await Git.changedFiles(in: worktree) } catch { failure = error.localizedDescription }
        }
    }

    private func outcome(_ kind: FileChange.Kind) -> String {
        switch kind {
        case .new: "New, will be deleted"
        case .edited: "Edits undone"
        case .deleted: "Restored"
        case .renamed: "Rename undone"
        }
    }
}

struct PageTitle: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.weight(.semibold))
            Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    func cardList(height: CGFloat) -> some View {
        listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10))
            .clipShape(.rect(cornerRadius: 10))
            .frame(height: height)
    }
}

enum DiskUsage {
    /// Space used on disk by a file or everything in a folder.
    @concurrent static func size(of place: Place) async -> Int64? {
        if let host = place.host { return await Remote.size(of: place.path, on: host) }
        let path = place.path
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey]
        func size(_ url: URL) -> Int64 { Int64((try? url.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0) }
        let root = URL(filePath: path)
        var total = size(root)
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { return total }
        while let file = files.nextObject() as? URL {
            if Task.isCancelled { break }
            total += size(file)
        }
        return total
    }
}
