import Foundation

/// Something ssh would normally ask in a terminal.
struct Question: Equatable, Sendable {
    enum Kind: Equatable {
        case password
        case passphrase(key: String)
        case identity(fingerprint: String)
        /// A one-time code, a security key's PIN, or whatever else a server thinks of.
        case other
    }

    let kind: Kind
    let text: String
    /// Asked again because the last answer was wrong.
    let isRepeat: Bool

    init(_ text: String, isRepeat: Bool = false) {
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isRepeat = isRepeat
        kind = if text.contains("(yes/no") {
            .identity(fingerprint: text.firstMatch(of: /fingerprint is:?\s+(\S+)/).map { $0.1.trimmingCharacters(in: ["."]) } ?? "")
        } else if let match = text.firstMatch(of: /^Enter passphrase for (?:key )?'?(.+?)'?:\s*$/) {
            .passphrase(key: String(match.1))
        } else if text.contains(/(?i)(?:^|'s |\) )password:\s*$/) {
            .password
        } else {
            .other
        }
    }
}

/// Connects to a server with the user there to answer ssh's questions, and leaves the shared connection open for other commands.
/// If that took a password, their public key is added to the server, as `ssh-copy-id` does, so later connections don't need it.
enum SignIn {
    static func start(on host: String, ask: @escaping @MainActor (Question) async -> String?) async throws {
        let settings = await SSH.settings(for: host)
        let channel = try QuestionChannel()
        let conversation = Task {
            var previous: String?, tookPassword = false
            for await text in channel.questions {
                let question = Question(text, isRepeat: text == previous)
                previous = text
                guard let answer = await ask(question) else {
                    channel.close()
                    throw CancellationError()
                }
                tookPassword = tookPassword || question.kind == .password
                channel.answer(answer)
            }
            return tookPassword
        }

        // Without this, an unlocked key would be locked again for the next command. A stricter choice of the user's stands.
        let agent = settings["addkeystoagent"] == ["false"] ? ["-o", "AddKeysToAgent=yes"] : []
        var failure: CommandError?
        do {
            // Run as a local command, since it takes as long as the user does and mustn't hold up others.
            _ = try await withTaskCancellationHandler {
                try await Shell.run(SSH.command(["true"], on: host, options: agent, asks: true), at: Place("sign in to \(host)"),
                                    environment: channel.environment, timeout: nil)
            } onCancel: {
                channel.close()
            }
        } catch let error as CommandError {
            failure = error
        }
        channel.close()
        let tookPassword = try await conversation.value
        try Task.checkCancellation()
        if let failure {
            let refused = failure.message.contains("Permission denied") || failure.message.contains("Too many authentication")
            throw refused ? CommandError(message: "\(host) refused the sign-in. Check the user name and try again.") : SSH.failure(failure.message, host: host)
        }

        if tookPassword {
            guard let key = await publicKey(settings) else {
                throw CommandError(message: "Signed in, but this Mac has no SSH key to use from now on. Run ssh-keygen in a terminal to make one, then try again.")
            }
            _ = try await Shell.run(["sh", "-c", addKeyScript, "flash", key], at: Place("", on: host))
        }
    }

    static let addKeyScript = #"""
        umask 077
        file="$HOME/.ssh/authorized_keys"
        mkdir -p "$HOME/.ssh" && touch "$file" || exit 1
        grep -qxF "$1" "$file" && exit 0
        [ -z "$(tail -c 1 "$file")" ] || echo >> "$file"
        printf '%s\n' "$1" >> "$file" || exit 1
        if command -v restorecon > /dev/null; then restorecon -F "$HOME/.ssh" "$file" 2> /dev/null; fi
        exit 0
        """#

    /// The key ssh would offer this server: the first one set up for it that exists, or else the agent's first.
    private static func publicKey(_ settings: [String: [String]]) async -> String? {
        for file in settings["identityfile"] ?? [] {
            let path = (file as NSString).expandingTildeInPath + ".pub"
            if let key = try? String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").first { return String(key) }
        }
        return try? await Shell.run(["/usr/bin/ssh-add", "-L"], at: Place("/")).split(separator: "\n").first.map(String.init)
    }
}

/// Carries questions and answers between ssh and Flash. ssh runs a small script for each question, which passes it on
/// and waits. Both ways are named pipes in a private folder, so answers are never written to disk.
private final class QuestionChannel: Sendable {
    let questions: AsyncStream<String>
    let environment: [String: String]
    private let folder: URL
    private let answers: FileHandle
    private let source: DispatchSourceRead

    init() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Flash-\(UUID().uuidString)")
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let script = folder.appending(path: "ask").path(percentEncoded: false)
        // Without an answer the script stops ssh, which would otherwise take that for an empty one and ask again.
        // "none" is a reminder to touch a security key: ssh ends the script itself once that's done.
        try """
            #!/bin/sh
            [ "$SSH_ASKPASS_PROMPT" = none ] && exec sleep 120
            cd "$FLASH_QUESTIONS" 2> /dev/null && printf '%s\\0' "$1" > question && IFS= read -r answer 2> /dev/null < answer || { kill $PPID; exit 1; }
            printf '%s\\n' "$answer"

            """.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        environment = ["SSH_ASKPASS": script, "SSH_ASKPASS_REQUIRE": "force", "FLASH_QUESTIONS": folder.path(percentEncoded: false)]

        // Opened for both reading and writing, so neither opening nor reading depends on the script being there.
        func pipe(_ name: String) throws -> Int32 {
            let path = folder.appending(path: name).path(percentEncoded: false)
            guard mkfifo(path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let descriptor = Darwin.open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            return descriptor
        }
        let question = try pipe("question")
        answers = FileHandle(fileDescriptor: try pipe("answer"), closeOnDealloc: true)

        let source = DispatchSource.makeReadSource(fileDescriptor: question, queue: DispatchQueue(label: "app.flash.mac.questions"))
        self.source = source
        let (questions, continuation) = AsyncStream.makeStream(of: String.self)
        self.questions = questions
        nonisolated(unsafe) var received = Data()
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(question, &buffer, buffer.count)
            if count > 0 { received.append(contentsOf: buffer[..<count]) }
            while let end = received.firstIndex(of: 0) {
                continuation.yield(String(decoding: received[..<end], as: UTF8.self))
                received = Data(received[(end + 1)...])
            }
        }
        source.setCancelHandler {
            Darwin.close(question)
            continuation.finish()
        }
        source.activate()
    }

    func answer(_ text: String) { try? answers.write(contentsOf: Data((text + "\n").utf8)) }

    /// A script still waiting for an answer finds that none will come.
    func close() {
        try? FileManager.default.removeItem(at: folder)
        try? answers.close()
        source.cancel()
    }
}
