import AppKit
import Observation
import SwiftUI

/// What the capsule shows.
struct CapsuleContent {
    enum Icon { case busy, done, question, warning, error, restored, copied }
    struct Action {
        var title: String
        var run: () -> Void
    }
    struct Choice {
        var title: String
        var menu: [Action] = []  // non-empty: the button opens this menu instead of choosing
        var run: () -> Void = {}
    }

    var icon: Icon
    var text: String
    var detail: String?  // the second line of the detailed capsule
    var started: Date?  // shows elapsed seconds
    var usual: Double?  // seconds a rewrite usually takes
    var actions: [Action] = []
    var choices: [Choice] = []
    var onCancel: (() -> Void)?  // while rewriting: an X appears on hover
}

@Observable
final class CapsuleModel {
    var content = CapsuleContent(icon: .busy, text: "")
    var hovering = false
}

/// The capsule: a small panel above the text box that never takes focus from the app you're in.
final class CapsulePanel {
    private let model = CapsuleModel()
    private var hideTask: Task<Void, Never>?
    private let margin: CGFloat = 28  // room for the shadow

    private lazy var panel: NSPanel = {
        let panel = ClickablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.becomesKeyOnlyIfNeeded = true  // buttons work; keyboard focus stays in the app you're typing in
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        let host = FirstMouseHostingView(rootView: AnyView(CapsuleView(model: model).padding(margin)))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        return panel
    }()

    /// Shows `content` centred on the top edge of `anchor` (the text box, in screen coordinates), or
    /// at the bottom centre of `window` when there is no text box. Hides after `seconds`, if given.
    func show(_ content: CapsuleContent, anchor: CGRect?, window: CGRect? = nil, hideAfter seconds: Double? = nil) {
        hideTask?.cancel()
        model.content = content
        // A transparent window lets clicks through to the app below. Take them while there's a
        // button to press (Undo, Retry, the X, model choices); let them through otherwise.
        panel.ignoresMouseEvents = content.actions.isEmpty && content.choices.isEmpty && content.onCancel == nil
        guard let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor ?? window ?? .zero) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        var origin: CGPoint
        if let anchor {
            origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 8 - margin)
            if origin.y + size.height - margin > visible.maxY { origin.y = anchor.maxY - size.height + margin - 8 }
        } else if let window {
            origin = CGPoint(x: window.midX - size.width / 2, y: window.minY + 24 - margin)
        } else {
            origin = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + 80)
        }
        origin.x = max(visible.minX + 8 - margin, min(origin.x, visible.maxX - size.width + margin - 8))
        origin.y = max(visible.minY + 8 - margin, origin.y)
        let appearing = !panel.isVisible
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        if appearing || panel.alphaValue < 1 {
            panel.alphaValue = 1  // a shortcut's feedback appears at once; only the exit fades
            panel.orderFrontRegardless()
        }
        if let seconds {
            hideTask = Task {
                try? await Task.sleep(for: .seconds(seconds))
                while !Task.isCancelled, model.hovering { try? await Task.sleep(for: .milliseconds(300)) }
                if !Task.isCancelled { hide() }
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { if self.panel.alphaValue == 0 { self.panel.orderOut(nil) } }
        }
    }

    var isVisible: Bool { panel.isVisible }

    /// Opens the menu of a choice button under the capsule.
    func popUp(_ actions: [CapsuleContent.Action]) {
        let menu = NSMenu()
        for action in actions {
            let item = NSMenuItem(title: action.title, action: #selector(MenuAction.fire), keyEquivalent: "")
            let target = MenuAction(action.run)
            item.target = target
            item.representedObject = target
            menu.addItem(item)
        }
        guard let view = panel.contentView else { return }
        menu.popUp(positioning: nil, at: CGPoint(x: view.bounds.maxX - margin - 120, y: margin - 4), in: view)
    }
}

final class MenuAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

/// Lets a click act on the capsule although its panel is never the key window.
/// A borderless panel only delivers clicks to its buttons if it may become key; with
/// becomesKeyOnlyIfNeeded it never actually does for a button click.
private final class ClickablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class FirstMouseHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active  // the panel is never key; without this the material goes flat
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// A plain button that dims while pressed.
private struct PressedStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1).contentShape(Rectangle())
    }
}

struct CapsuleView: View {
    let model: CapsuleModel
    var demo = false  // drawn inside a window (first run) rather than in the panel
    @Environment(\.colorScheme) private var scheme

    private var content: CapsuleContent { model.content }
    private var twoLine: Bool { content.detail != nil }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: twoLine ? 16 : 15, style: .continuous)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 7) {
                icon
                Text(content.text)
                if let started = content.started {
                    TimelineView(.periodic(from: started, by: 1)) { timeline in
                        Text(elapsed(since: started, now: timeline.date)).fontWeight(.regular).foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                ForEach(Array(content.choices.enumerated()), id: \.offset) { index, choice in
                    Button(action: choice.run) {
                        HStack(spacing: 4) {
                            Text("\(index + 1)").font(.system(size: 10.5, weight: .semibold)).opacity(0.72)
                            Text(choice.title)
                            if !choice.menu.isEmpty { Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)) }
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10)
                        .frame(height: 22)
                        .foregroundStyle(index == 0 ? Color.white : Color.primary)
                        .background(index == 0 ? AnyShapeStyle(Color.brand) : AnyShapeStyle(.primary.opacity(0.09)), in: Capsule())
                    }
                    .padding(.leading, index == 0 ? 4 : 0)
                }
                if let cancel = content.onCancel {
                    // Always there while rewriting, so it can't vanish under the pointer; faint until hovered.
                    Button(action: cancel) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.secondary)
                            .opacity(model.hovering ? 1 : 0.45)
                    }
                    .help("Stop rewriting (Esc); your text stays as it is")
                    .accessibilityLabel("Stop rewriting")
                }
                ForEach(Array(content.actions.enumerated()), id: \.offset) { _, action in
                    Rectangle().fill(.primary.opacity(0.12)).frame(width: 0.5, height: 14).padding(.horizontal, 2)
                    Button(action.title, action: action.run).foregroundStyle(Color.brandInk)
                }
            }
            .frame(height: twoLine ? 20 : 30)
            if let detail = content.detail {
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 25).frame(height: 14)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .buttonStyle(PressedStyle())
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 9)
        .padding(.trailing, content.choices.isEmpty ? (twoLine ? 14 : 12) : 6)
        .frame(height: twoLine ? 46 : 30)
        .background {
            ZStack {
                if demo { Rectangle().fill(.regularMaterial) } else { Backdrop() }
                Rectangle().fill(scheme == .dark ? Color(red: 0.15, green: 0.15, blue: 0.165).opacity(0.62) : Color(red: 0.965, green: 0.965, blue: 0.972).opacity(0.7))
            }
            .clipShape(shape)
        }
        .overlay { shape.strokeBorder(.white.opacity(scheme == .dark ? 0.2 : 0.85), lineWidth: 0.5) }
        .overlay { shape.inset(by: -0.5).strokeBorder(.black.opacity(scheme == .dark ? 0.6 : 0.16), lineWidth: 0.5) }
        .compositingGroup()
        .shadow(color: .black.opacity(demo ? 0.14 : (scheme == .dark ? 0.45 : 0.2)), radius: demo ? 8 : 14, y: demo ? 6 : 10)
        .shadow(color: .black.opacity(demo ? 0 : (scheme == .dark ? 0.3 : 0.1)), radius: 3, y: 2)
        .onHover { model.hovering = $0 }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var icon: some View {
        switch content.icon {
        case .busy: MarkView(busy: true).foregroundStyle(Color.brandInk).id(content.started)
        case .done: symbol("checkmark", .good, weight: .semibold)
        case .question: symbol("questionmark.circle.fill", .caution)
        case .warning: symbol("exclamationmark.triangle.fill", .caution)
        case .error: symbol("exclamationmark.triangle.fill", .bad)
        case .restored: symbol("arrow.uturn.backward", .secondary, weight: .semibold)
        case .copied: symbol("doc.on.clipboard", .secondary)
        }
    }

    private func symbol(_ name: String, _ color: Color, weight: Font.Weight = .regular) -> some View {
        Image(systemName: name).font(.system(size: 14, weight: weight)).foregroundStyle(color).frame(width: 18)
    }

    private func elapsed(since start: Date, now: Date) -> String {
        let seconds = "\(max(0, Int(now.timeIntervalSince(start))))s"
        guard let usual = content.usual, usual >= 1 else { return seconds }
        return "\(seconds) · usually \(Int(usual.rounded()))s"
    }
}
