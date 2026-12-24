import SwiftUI

/// Adds repositories from another machine, one question at a time: which server, whatever ssh needs to know, which folders.
struct AddRemotePage: View {
    let store: Store
    /// A server that only needs signing in to again, for projects already added.
    let signInTo: String?
    let close: () -> Void

    private enum Phase {
        case server(String?)
        case working(String)
        case question(host: String, Question)
        case folders(host: String, repositories: [String])
    }

    @State private var phase = Phase.server(nil)
    @State private var address = ""
    @State private var knownHosts: [String] = []
    @State private var answer = ""
    @State private var pending: CheckedContinuation<String?, Never>?
    @State private var attempt: Task<Void, Never>?
    @State private var chosen: Set<String> = []
    @State private var folder = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch phase {
            case .server(let failure): serverStep(failure)
            case .working(let message):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(message).foregroundStyle(.secondary)
                    Spacer()
                    cancel
                }
            case .question(let host, let question): questionStep(host, question)
            case .folders(let host, let repositories): folderStep(host, repositories)
            }
        }
        .padding(16)
        .task { knownHosts = await Task.detached { SSH.knownHosts() }.value }
        .onAppear {
            // Closing and reopening the panel gets here again. A task of its own isn't cancelled by that.
            guard let signInTo, address.isEmpty else { return }
            address = signInTo
            attempt = Task { await connect() }
        }
    }

    // MARK: Steps

    /// Servers already in use come first, then the rest of the SSH config.
    private var servers: [String] {
        let used = store.remoteHosts.sorted()
        return used + knownHosts.filter { !used.contains($0) }
    }

    @ViewBuilder private func serverStep(_ failure: String?) -> some View {
        PageTitle(title: "Add from a Server", subtitle: "Which machine is your code on?")
        TextField("Server", text: $address, prompt: Text("user@server"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .autocorrectionDisabled()
            .focused($isFieldFocused)
            .onAppear { isFieldFocused = true }
            .onChange(of: address) { if case .server = phase { phase = .server(nil) } }
        if let failure { warning(failure) }
        if !servers.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(servers, id: \.self) { host in
                        ServerRow(host: host) {
                            address = host
                            attempt = Task { await connect() }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(CGFloat(servers.count) * ServerRow.height, 200))
            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10))
            .clipShape(.rect(cornerRadius: 10))
        }
        HStack {
            Spacer()
            cancel
            Button("Connect") { attempt = Task { await connect() } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(SSH.parse(address) == nil)
        }
    }

    @ViewBuilder private func questionStep(_ host: String, _ question: Question) -> some View {
        let (title, subtitle, button) = switch question.kind {
        case .password: ("Sign In to \(host)", "Enter the password you use on this server. Flash uses it once, to add this Mac’s SSH key there, and doesn’t save it.", "Sign In")
        case .passphrase(let key): ("Unlock Your SSH Key", "Enter the passphrase for \((key as NSString).abbreviatingWithTildeInPath). Flash hands it to ssh and doesn’t save it.", "Unlock")
        case .identity: ("Trust \(host)?", "This Mac hasn’t connected to it before. If you know the server’s fingerprint, check that it’s the same as this one.", "Trust")
        case .other: ("\(host) Asks", question.text, "Continue")
        }
        PageTitle(title: title, subtitle: subtitle)
        if case .identity(let fingerprint) = question.kind {
            Text(fingerprint).font(.callout.monospaced()).textSelection(.enabled)
        } else {
            SecureField(title, text: $answer, prompt: Text(question.placeholder))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($isFieldFocused)
                .onAppear { isFieldFocused = true }
        }
        if question.isRepeat { warning("That didn’t work. Try again.") }
        HStack {
            if signInTo == nil { back }
            Spacer()
            cancel
            if case .identity = question.kind {
                Button(button) { reply("yes", host) }.buttonStyle(.borderedProminent)
            } else {
                Button(button) { reply(answer, host) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(answer.isEmpty)
            }
        }
    }

    @ViewBuilder private func folderStep(_ host: String, _ repositories: [String]) -> some View {
        PageTitle(title: "Choose Projects", subtitle: repositories.isEmpty
            ? "Connected to \(host), but found no repositories in the home folder. Enter where yours is."
            : "Repositories found on \(host).")
        if !repositories.isEmpty {
            List(repositories, id: \.self) { path in
                Toggle(isOn: Binding(get: { chosen.contains(path) }, set: { if $0 { chosen.insert(path) } else { chosen.remove(path) } })) {
                    HStack(spacing: 8) {
                        Text((path as NSString).lastPathComponent).fontWeight(.medium)
                        Text((path as NSString).deletingLastPathComponent).foregroundStyle(.secondary).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1)
                    .padding(.leading, 4)
                    .contentShape(.rect)
                }
            }
            .cardList(height: min(CGFloat(repositories.count) * 24 + 20, 260))
        }
        TextField("Folder", text: $folder, prompt: Text(repositories.isEmpty ? "~/code/app" : "Or another folder, such as ~/code/app"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
        HStack {
            back
            Spacer()
            cancel
            Button(chosenFolders.count > 1 ? "Add \(chosenFolders.count) Projects" : "Add Project") { Task { await add(from: host, repositories) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosenFolders.isEmpty)
        }
    }

    private var cancel: some View {
        Button("Cancel", role: .cancel) {
            attempt?.cancel()
            reply(nil, "")
            close()
        }
        .keyboardShortcut(.cancelAction)
    }

    private var back: some View {
        Button("Back") {
            reply(nil, "")
            phase = .server(nil)
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.caution).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private var chosenFolders: [String] {
        let typed = folder.trimmingCharacters(in: .whitespaces)
        return chosen.sorted() + (typed.isEmpty ? [] : [typed])
    }

    // MARK: Actions

    private func connect() async {
        guard let (host, path) = SSH.parse(address) else { return }
        phase = .working("Connecting to \(host)…")
        do {
            try await SignIn.start(on: host) { question in
                await withCheckedContinuation {
                    pending = $0
                    phase = .question(host: host, question)
                }
            }
            if signInTo == nil {
                try await findRepositories(on: host, path: path)
            } else if !Task.isCancelled {
                for project in store.projects where project.host == host { await store.refresh(project) }
                close()
            }
        } catch is CancellationError {
            // Back or Cancel has already moved on.
        } catch {
            phase = .server(error.localizedDescription)
        }
    }

    /// Answers ssh, or tells it to give up.
    private func reply(_ text: String?, _ host: String) {
        answer = ""
        if text != nil { phase = .working("Connecting to \(host)…") }
        pending?.resume(returning: text)
        pending = nil
    }

    private func findRepositories(on host: String, path: String?) async throws {
        let added = Set(store.projects.map(\.place))
        let repositories = try await Remote.repositories(on: host).filter { !added.contains(Place($0, on: host)) }
        folder = path ?? ""
        chosen = path == nil && repositories.count == 1 ? Set(repositories) : []
        phase = .folders(host: host, repositories: repositories)
    }

    private func add(from host: String, _ repositories: [String]) async {
        let folders = chosenFolders.map { Place($0, on: host) }
        phase = .working(folders.count > 1 ? "Adding \(folders.count) projects…" : "Adding project…")
        if await store.add(folders) { close() } else { phase = .folders(host: host, repositories: repositories) }
    }
}

private struct ServerRow: View {
    static let height: CGFloat = 36

    let host: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").foregroundStyle(.secondary)
                Text(host).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .background(.primary.opacity(isHovered ? 0.07 : 0))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Connect to \(host)")
    }
}

private extension Question {
    var placeholder: String {
        switch kind {
        case .password: "Password"
        case .passphrase: "Passphrase"
        case .identity, .other: "Answer"
        }
    }
}
