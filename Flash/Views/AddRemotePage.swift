import SwiftUI

/// Adds repositories from another machine: connect to it, then pick from what's there or type a folder.
struct AddRemotePage: View {
    let store: Store
    let close: () -> Void

    private enum Phase {
        case idle, connecting
        case connected(host: String, repositories: [String])
        case failed(String)
    }

    @State private var address = ""
    @State private var knownHosts: [String] = []
    @State private var phase = Phase.idle
    @State private var chosen: Set<String> = []
    @State private var folder = ""
    @State private var isAdding = false
    @FocusState private var isAddressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle(title: "Add over SSH", subtitle: "Flash uses your own SSH keys and settings, and installs nothing on the other machine.")

            HStack {
                TextField("Server", text: $address, prompt: Text("user@server, or a name from your SSH config"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($isAddressFocused)
                    .onSubmit { Task { await connect() } }
                    .onChange(of: address) { if case .connecting = phase {} else { phase = .idle } }
                Button("Connect") { Task { await connect() } }.disabled(SSH.parse(address) == nil || isBusy)
            }
            .disabled(isBusy)

            switch phase {
            case .idle: savedHosts
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting and looking for repositories…").foregroundStyle(.secondary)
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.caution).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            case .connected(_, let repositories): picker(repositories)
            }

            HStack {
                if isAdding { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { close() }.keyboardShortcut(.cancelAction)
                if case .connected(let host, _) = phase {
                    let folders = chosenFolders
                    Button(folders.count > 1 ? "Add \(folders.count) Projects" : "Add Project") { Task { await add(folders, on: host) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(folders.isEmpty || isAdding)
                }
            }
        }
        .padding(16)
        .task {
            isAddressFocused = true
            knownHosts = await Task.detached { SSH.knownHosts() }.value
        }
    }

    private var isBusy: Bool { if case .connecting = phase { true } else { isAdding } }

    private var chosenFolders: [String] {
        let typed = folder.trimmingCharacters(in: .whitespaces)
        return chosen.sorted() + (typed.isEmpty ? [] : [typed])
    }

    @ViewBuilder private var savedHosts: some View {
        if !knownHosts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("From your SSH config").font(.callout).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(knownHosts, id: \.self) { host in
                            Button(host) {
                                address = host
                                Task { await connect() }
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }

    @ViewBuilder private func picker(_ repositories: [String]) -> some View {
        if repositories.isEmpty {
            Text("Connected. No repositories were found in the home folder, so enter where yours is.").foregroundStyle(.secondary)
        } else {
            List(repositories, id: \.self) { path in
                Toggle(isOn: Binding(get: { chosen.contains(path) }, set: { if $0 { chosen.insert(path) } else { chosen.remove(path) } })) {
                    HStack(spacing: 8) {
                        Text((path as NSString).lastPathComponent).fontWeight(.medium)
                        Text((path as NSString).deletingLastPathComponent).foregroundStyle(.secondary).truncationMode(.middle)
                    }
                    .lineLimit(1)
                    .padding(.leading, 4)
                }
            }
            .cardList(height: min(CGFloat(repositories.count) * 24 + 20, 260))
        }
        TextField("Folder", text: $folder, prompt: Text(repositories.isEmpty ? "~/code/app" : "Or another folder, such as ~/code/app"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
    }

    private func connect() async {
        guard !isBusy, let (host, path) = SSH.parse(address) else { return }
        phase = .connecting
        chosen = []
        do {
            let repositories = try await Remote.repositories(on: host)
            folder = path ?? ""
            phase = .connected(host: host, repositories: repositories)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func add(_ folders: [String], on host: String) async {
        isAdding = true
        let isDone = await store.add(folders.map { Place($0, on: host) })
        isAdding = false
        if isDone { close() }
    }
}
