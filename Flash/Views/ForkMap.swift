import SwiftUI

/// Places each worktree where it left the trunk: further left means further behind.
struct ForkLayout {
    static let width: CGFloat = 92
    static let headerHeight: CGFloat = 40
    static let rowHeight: CGFloat = 52
    static let mainRowHeight: CGFloat = 68
    /// Every branch ends here, in line with the trunk's own node, so the names beside them share one edge.
    static let nodeX: CGFloat = 74
    private static let left: CGFloat = 18
    private static let right: CGFloat = 54
    private static let laneWidth: CGFloat = 9
    private static let bend: CGFloat = 10

    /// The main folder, then the rest from least to most behind. The main folder sits above the trunk and the others
    /// hang below it in that order, so no two branches cross.
    let worktrees: [Worktree]
    private let statuses: [Worktree.ID: GitStatus]
    private let furthest: Int

    init(worktrees: [Worktree], statuses: [Worktree.ID: GitStatus]) {
        self.statuses = statuses
        func rank(_ worktree: Worktree) -> (Int, Int, String) {
            (worktree.isMain ? 0 : 1, statuses[worktree.id]?.behind ?? .max, worktree.path)
        }
        self.worktrees = worktrees.sorted { rank($0) < rank($1) }
        furthest = max(10, worktrees.compactMap { statuses[$0.id]?.behind }.max() ?? 0)
    }

    private var hasMain: Bool { worktrees.first?.isMain == true }
    private var headerTop: CGFloat { hasMain ? Self.mainRowHeight : 0 }
    var trunkY: CGFloat { headerTop + Self.headerHeight / 2 }
    var height: CGFloat { headerTop + Self.headerHeight + CGFloat(worktrees.count - (hasMain ? 1 : 0)) * Self.rowHeight }

    private func rowY(_ row: Int) -> CGFloat {
        if worktrees[row].isMain { return Self.mainRowHeight / 2 }
        return headerTop + Self.headerHeight + (CGFloat(row - (hasMain ? 1 : 0)) + 0.5) * Self.rowHeight
    }

    /// Logarithmic, so 3 behind and 300 behind both stay readable, and in lanes, so lines share a track or keep clear of each other.
    func forkX(behind: Int) -> CGFloat {
        let lanes = (Self.right - Self.left) / Self.laneWidth
        return Self.right - Self.laneWidth * (lanes * log1p(Double(behind)) / log1p(Double(furthest))).rounded()
    }

    struct Branch {
        let path: Path
        let tip: CGPoint
    }

    func branch(at row: Int) -> Branch {
        let y = rowY(row), tip = CGPoint(x: Self.nodeX, y: rowY(row))
        guard let behind = statuses[worktrees[row].id]?.behind else {
            return Branch(path: Path(), tip: tip)
        }
        let x = forkX(behind: behind)
        let path = Path {
            $0.move(to: CGPoint(x: x, y: trunkY))
            $0.addLine(to: CGPoint(x: x, y: y < trunkY ? y + Self.bend : y - Self.bend))
            $0.addQuadCurve(to: CGPoint(x: x + Self.bend, y: y), control: CGPoint(x: x, y: y))
            $0.addLine(to: tip)
        }
        return Branch(path: path, tip: tip)
    }
}

struct ForkMap: View {
    let layout: ForkLayout
    let activities: [Worktree.ID: Activity]

    var body: some View {
        let branches = layout.worktrees.indices.map(layout.branch)
        let live = layout.worktrees.map { (activities[$0.id]?.state ?? .idle) != .idle }

        Canvas { context, _ in
            let trunk = Path {
                $0.move(to: CGPoint(x: 4, y: layout.trunkY))
                $0.addLine(to: CGPoint(x: ForkLayout.nodeX, y: layout.trunkY))
            }
            context.stroke(trunk, with: .linearGradient(
                Gradient(colors: [.mapLine.opacity(0), .mapTrunk]),
                startPoint: CGPoint(x: 4, y: 0), endPoint: CGPoint(x: 20, y: 0)
            ), style: StrokeStyle(lineWidth: 3, lineCap: .round))

            // Live branches go on top wherever they share a stretch with idle ones.
            for isLive in [false, true] {
                for (branch, state) in zip(branches, live) where state == isLive {
                    context.stroke(branch.path, with: .color(isLive ? .liveDim : .mapLine),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            for (branch, isLive) in zip(branches, live) {
                if isLive { context.fill(circle(branch.tip, 8.5), with: .color(.live.opacity(0.2))) }
                context.fill(circle(branch.tip, 4.5), with: .color(isLive ? .live : .mapNode))
                if !isLive { context.stroke(circle(branch.tip, 4), with: .color(.mapTrunk), lineWidth: 1.5) }
            }
            context.fill(circle(CGPoint(x: ForkLayout.nodeX, y: layout.trunkY), 5), with: .color(.mapTrunk))
        }
        .overlay {
            FlowView(streams: layout.worktrees.indices.filter { live[$0] }.map { row in
                let worktree = layout.worktrees[row]
                return FlowView.Stream(id: worktree.id, path: branches[row].path.cgPath, cpu: activities[worktree.id]?.cpu ?? 0)
            })
        }
        .frame(width: ForkLayout.width, height: layout.height)
        .accessibilityHidden(true) // Each row says the same thing in words.
    }

    private func circle(_ center: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}

/// Dots running along live branches, faster the harder the CPU is working.
/// Core Animation moves them outside this process, so watching costs next to nothing.
struct FlowView: NSViewRepresentable {
    struct Stream {
        let id: String
        let path: CGPath
        let cpu: Double
        /// Points per second, in steps so small CPU changes don't restart the animation.
        var speed: Double {
            switch cpu {
            case ..<2: 10
            case ..<15: 24
            case ..<60: 52
            default: 110
            }
        }
    }

    let streams: [Stream]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    final class FlippedView: NSView {
        var layers: [String: CAShapeLayer] = [:]
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> FlippedView {
        let view = FlippedView()
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: FlippedView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let visible = reduceMotion ? [] : streams
        for (id, layer) in view.layers where !visible.contains(where: { $0.id == id }) {
            layer.removeFromSuperlayer()
            view.layers[id] = nil
        }
        for stream in visible {
            let layer = view.layers[stream.id] ?? {
                let layer = CAShapeLayer()
                layer.fillColor = nil
                layer.lineWidth = 2.5
                layer.lineCap = .round
                layer.lineDashPattern = [0.01, 24]
                view.layer?.addSublayer(layer)
                view.layers[stream.id] = layer
                return layer
            }()
            layer.path = stream.path
            view.effectiveAppearance.performAsCurrentDrawingAppearance { layer.strokeColor = NSColor(.live).cgColor }
            let duration = 24.01 / stream.speed
            if layer.animation(forKey: "flow")?.duration != duration {
                let animation = CABasicAnimation(keyPath: "lineDashPhase")
                animation.fromValue = 24.01
                animation.toValue = 0
                animation.duration = duration
                animation.repeatCount = .infinity
                animation.isRemovedOnCompletion = false
                layer.add(animation, forKey: "flow")
            }
        }
    }
}
