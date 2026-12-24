import AppKit
import SwiftUI

extension Color {
    static let live = adaptive(light: 0x0E9F6E, dark: 0x3CE6A0)
    static let liveDim = adaptive(light: 0x8FD3B8, dark: 0x1F6B4E)
    static let caution = adaptive(light: 0xB45309, dark: 0xFFB454)
    static let slow = adaptive(light: 0xC9302C, dark: 0xFF7A70)
    /// Behind white text on buttons that destroy something.
    static let danger = adaptive(light: 0xC62F2B, dark: 0xC93531)
    static let mapLine = adaptive(light: 0xD0D3D8, dark: 0x44474D)
    static let mapTrunk = adaptive(light: 0x8D939C, dark: 0x878D96)

    static let mapNode = adaptive(light: 0xF4F5F6, dark: 0x26282C)

    private static func adaptive(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

enum Format {
    static func cpu(_ value: Double) -> String { "\(Int(value.rounded()))%" }
    static func bytes(_ value: UInt64) -> String { Int64(clamping: value).formatted(.byteCount(style: .memory)) }
    static func disk(_ value: Int64) -> String { value.formatted(.byteCount(style: .file)) }
    static func appName(_ path: String) -> String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
    static func ago(_ date: Date) -> String { date.formatted(.relative(presentation: .numeric, unitsStyle: .wide)) }
    static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(value) \(value == 1 ? singular : plural ?? singular + "s")"
    }
}

@MainActor
enum Launcher {
    /// How an app is told to open a folder on another machine.
    enum Kind {
        case codeEditor(scheme: String)
        case zed
        case terminal
        case localOnly
    }

    struct Target: Identifiable {
        let url: URL
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
        let kind: Kind
    }

    /// Installed editors and terminals that can open a folder.
    private static let installed: [Target] = [
        ("com.microsoft.VSCode", .codeEditor(scheme: "vscode")), ("com.todesktop.230313mzl4w4u92", .codeEditor(scheme: "cursor")),
        ("dev.zed.Zed", .zed), ("com.mitchellh.ghostty", .terminal), ("com.googlecode.iterm2", .terminal),
        ("dev.warp.Warp-Stable", .localOnly), ("com.apple.Terminal", .terminal), ("com.apple.dt.Xcode", .localOnly),
    ].compactMap { (id: String, kind: Kind) in NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { Target(url: $0, kind: kind) } }

    static func targets(for place: Place) -> [Target] {
        place.host == nil ? installed : installed.filter { if case .localOnly = $0.kind { false } else { true } }
    }

    private static var icons: [String: NSImage] = [:]

    static func icon(for path: String) -> NSImage {
        if let icon = icons[path] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons[path] = icon
        return icon
    }

    private static let lastUsedKey = "lastUsedApp"

    /// The editor or terminal opened most recently, or the first one installed.
    static func preferred(for place: Place) -> Target? {
        let targets = targets(for: place)
        return targets.first { $0.url.path == UserDefaults.standard.string(forKey: lastUsedKey) } ?? targets.first
    }

    static func open(_ place: Place, with target: Target) throws {
        UserDefaults.standard.set(target.url.path, forKey: lastUsedKey)
        NSWorkspace.shared.open([try address(of: place, for: target)], withApplicationAt: target.url, configuration: NSWorkspace.OpenConfiguration())
    }

    private static func address(of place: Place, for target: Target) throws -> URL {
        guard let host = place.host else { return URL(filePath: place.path) }
        var address = URLComponents()
        address.path = place.path
        switch target.kind {
        case .codeEditor(let scheme):
            address.scheme = scheme
            address.host = "vscode-remote"
            address.path = "/ssh-remote+\(host)\(place.path)"
        case .zed:
            guard let base = URLComponents(string: SSH.destination(host)) else { break }
            (address.scheme, address.user, address.host, address.port) = (base.scheme, base.user, base.host, base.port)
        case .terminal, .localOnly:
            let session = "cd \(Shell.quoted(place.path)) && exec \"$SHELL\" -l"
            return try terminalScript(named: (place.path as NSString).lastPathComponent,
                                      "exec /usr/bin/ssh -t \(Shell.quoted(SSH.destination(host))) \(Shell.quoted(session))")
        }
        guard let url = address.url else { throw CommandError(message: "\(target.name) can’t open \(place.id).") }
        return url
    }

    /// Terminals run a .command file as it is, without needing permission to be controlled by Flash.
    private static func terminalScript(named name: String, _ body: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Flash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appending(path: "\(name).command")
        try "#!/bin/sh\nrm -rf \(Shell.quoted(folder.path(percentEncoded: false)))\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path(percentEncoded: false))
        return file
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct OpenMenuItems: View {
    let place: Place
    @Environment(Store.self) private var store

    var body: some View {
        ForEach(Launcher.targets(for: place)) { target in
            Button { store.launch(place, with: target) } label: {
                Label { Text(target.name) } icon: { Image(nsImage: Launcher.icon(for: target.url.path)) }
            }
        }
        Divider()
        if place.host == nil { Button("Show in Finder") { Launcher.reveal(place.path) } }
        Button("Copy Path") { Launcher.copy(place.path) }
    }
}

struct AppIcon: View {
    let path: String

    var body: some View {
        Image(nsImage: Launcher.icon(for: path))
            .resizable()
            .frame(width: 14, height: 14)
            .help("Running in \(Format.appName(path))")
            .accessibilityLabel("Running in \(Format.appName(path))")
    }
}

/// The app a process lives in, or a note that it runs on its own.
struct HostLabel: View {
    let app: String?

    var body: some View {
        if let app {
            HStack(spacing: 4) {
                AppIcon(path: app).accessibilityHidden(true)
                Text(Format.appName(app))
            }
        } else {
            Text("Background")
        }
    }
}

struct PortLink: View {
    let endpoint: Endpoint
    @Environment(Store.self) private var store

    var body: some View {
        let tunnel = endpoint.host == nil ? nil : store.tunnels.localPort(for: endpoint)
        Button { Task { await store.open(endpoint) } } label: {
            Text(":" + String(endpoint.port))
                .font(.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(Color.live)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.live.opacity(0.13), in: .capsule)
                .overlay { if tunnel != nil { Capsule().strokeBorder(Color.live.opacity(0.6)) } }
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .help(help(tunnel))
        .contextMenu {
            if let tunnel {
                Button("Copy localhost:\(String(tunnel))") { Launcher.copy("localhost:\(tunnel)") }
                Button("Close Tunnel") { store.tunnels.close(endpoint) }
            }
        }
    }

    private func help(_ tunnel: Int?) -> String {
        guard let host = endpoint.host else { return "Open localhost:\(endpoint.port) in your browser" }
        guard let tunnel else { return "Open port \(endpoint.port) on \(host) in your browser, through an SSH tunnel" }
        return "Port \(endpoint.port) on \(host) is open here at localhost:\(tunnel)"
    }
}

struct LineChangesLabel: View {
    let lines: LineChanges

    var body: some View {
        HStack(spacing: 5) {
            count("+", lines.added, .live)
            count("−", lines.removed, .slow)
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Format.count(lines.added, "line")) added, \(lines.removed) removed")
    }

    /// Only the sign is coloured, so green at a glance still means something is running.
    private func count(_ sign: String, _ value: Int, _ color: Color) -> some View {
        Text("\(Text(sign).foregroundStyle(color))\(value)").foregroundStyle(.secondary)
    }
}

struct ResponseLabel: View {
    let response: Response?

    var body: some View {
        switch response {
        case .time(let duration):
            let milliseconds = duration / .milliseconds(1)
            Text(milliseconds < 1000 ? "\(max(1, Int(milliseconds.rounded()))) ms" : String(format: "%.1f s", milliseconds / 1000))
                .foregroundStyle(milliseconds < 300 ? AnyShapeStyle(.foreground) : AnyShapeStyle(milliseconds < 1000 ? Color.caution : .slow))
        case .timedOut:
            Text("No reply").foregroundStyle(Color.slow)
        case .notHTTP:
            Text("Not HTTP").foregroundStyle(.secondary)
        case nil:
            Text("…").foregroundStyle(.secondary).accessibilityLabel("Measuring")
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    /// Shared by every row, so heights can be compared between worktrees.
    let ceiling: Double

    var body: some View {
        Canvas { context, size in
            // Marks the whole span, so a line that has only just started doesn't look broken.
            let floor = Path { $0.addLines([CGPoint(x: 0, y: size.height - 1), CGPoint(x: size.width, y: size.height - 1)]) }
            context.stroke(floor, with: .color(.mapLine), lineWidth: 1)
            guard values.count > 1 else { return }
            let step = size.width / CGFloat(Activity.historyLength - 1)
            let start = size.width - step * CGFloat(values.count - 1)
            let points = values.enumerated().map { index, value in
                CGPoint(x: start + CGFloat(index) * step, y: (size.height - 2) * (1 - min(value / ceiling, 1)) + 1)
            }
            let line = Path { $0.addLines(points) }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: start, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(Gradient(colors: [.live.opacity(0.3), .live.opacity(0.02)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .color(.live), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
