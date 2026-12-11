import AppKit
import ApplicationServices
import SwiftUI

/// First run: welcome, permissions, one API key, the guidance library, and a trial rewrite.
struct FirstRunView: View {
    let engine: Engine
    let rewriter: Rewriter
    var start = 0
    var done: () -> Void

    private enum Page { case welcome, permissions, key, guidance, tryIt }
    @State private var pages: [Page] = [.welcome, .permissions, .key, .guidance, .tryIt]
    @State private var index = 0
    @State private var canContinue = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch pages[index] {
                case .welcome: WelcomePage()
                case .permissions: PermissionsPage()
                case .key: KeyPage(engine: engine, ready: $canContinue)
                case .guidance: GuidancePage(engine: engine, ready: $canContinue)
                case .tryIt: TryItPage(engine: engine, rewriter: rewriter, ready: $canContinue)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(pages.indices, id: \.self) { dot in
                        Circle().fill(.primary.opacity(dot == index ? 0.58 : 0.1)).frame(width: 6, height: 6)
                    }
                }
                .accessibilityLabel("Page \(index + 1) of \(pages.count)")
                Spacer()
                if index > 0 { Button("Back") { go(to: index - 1) } }
                Button(index == pages.count - 1 ? "Done" : "Continue") {
                    if index == pages.count - 1 { done() } else { go(to: index + 1) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canContinue)
            }
            .controlSize(.large)
        }
        .padding(EdgeInsets(top: 54, leading: 44, bottom: 20, trailing: 24))
        .frame(width: 600, height: 480)
        .background(Color(nsColor: .textBackgroundColor))
        .ignoresSafeArea()
        .onAppear { index = min(max(start, 0), pages.count - 1) }
        .task {
            // A library that is already installed needs no page.
            if let status = try? await engine.guidesStatus(), (status.pages ?? 0) > 0, pages[index] != .guidance {
                let current = pages[index]
                pages.removeAll { $0 == .guidance }
                index = pages.firstIndex(of: current) ?? 0
            }
        }
    }

    private func go(to page: Int) {
        canContinue = true
        index = page
    }
}

private struct Heading: View {
    let title: String
    var symbol: String?

    var body: some View {
        if let symbol {
            Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(Color.brandInk).frame(width: 48, height: 48)
                .background(Color.brand.opacity(0.14), in: RoundedRectangle(cornerRadius: 12)).padding(.bottom, 14)
        }
        Text(title).font(.system(size: 22, weight: .bold)).padding(.bottom, 6)
    }
}

private struct Prose: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 13)).lineSpacing(3).foregroundStyle(.secondary)
            .frame(maxWidth: 470, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
}

private struct Box<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(.primary.opacity(0.028), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
    }
}

private struct WelcomePage: View {
    private let before = "um can you check the signup form on the pricing page, not the homepage one, I think people are dropping off at the phone number field. don't change anything yet, just tell me what you find"
    private let after = "Check the signup form on the pricing page, not the one on the homepage. I think people are dropping off at the phone number field.\n\nDon't change anything yet. Just tell me what you find."

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppIconView(size: 48).padding(.bottom, 14)
            Heading(title: "Welcome to Bitfluent")
            Prose("Say or type a prompt the rough way. Bitfluent rewrites it the way the model's own prompting guide recommends, in the text box you typed it in.")
                .padding(.bottom, 14)
            HStack(alignment: .top, spacing: 8) {
                example(before).foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.system(size: 11)).foregroundStyle(.tertiary).frame(maxHeight: .infinity)
                example(after)
            }
            .fixedSize(horizontal: false, vertical: true).padding(.trailing, 20)
            Prose("Your meaning and facts stay, and filler goes. Nothing is sent until you press Return.").padding(.top, 14)
        }
    }

    private func example(_ text: String) -> some View {
        Box {
            Text(text).font(.system(size: 12)).lineSpacing(2.5).padding(EdgeInsets(top: 9, leading: 11, bottom: 9, trailing: 11))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct PermissionsPage: View {
    @State private var accessibility = AXIsProcessTrusted()
    @State private var screen = CGPreflightScreenCaptureAccess()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading(title: "Let Bitfluent read and replace your prompt", symbol: "hand.raised.fill")
            Box {
                row("Accessibility", nil, "Reads the text you selected, the model picker's label and the last few messages in the front window. Replaces your text with the rewrite.", accessibility) {
                    AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    Permissions.openAccessibilitySettings()
                }
                Divider().padding(.horizontal, 12)
                row("Screen Recording", "optional", "For apps that expose no text. The front window is read from a screenshot, on this Mac. macOS shows a purple dot in the menu bar while it does.", screen) {
                    CGRequestScreenCaptureAccess()
                    Permissions.openScreenRecordingSettings()
                }
            }
            .padding(EdgeInsets(top: 10, leading: 0, bottom: 0, trailing: 20))
        }
        .task {
            while !Task.isCancelled {
                accessibility = AXIsProcessTrusted()
                screen = CGPreflightScreenCaptureAccess()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(_ title: String, _ note: String?, _ detail: String, _ allowed: Bool, open: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title).fontWeight(.medium)
                    if let note { Text("· \(note)").foregroundStyle(.secondary) }
                }
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: 350, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if allowed {
                Label("Allowed", systemImage: "checkmark.circle.fill").fontWeight(.medium).foregroundStyle(Color.good)
            } else {
                Button("Open Settings…", action: open)
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
    }
}

private struct KeyPage: View {
    let engine: Engine
    @Binding var ready: Bool
    @State private var provider = "google"
    @State private var key = ""
    @State private var checker = KeyChecker()
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading(title: "Add an API key", symbol: "key.fill")
            Prose("Rewrites run on your own key. Start with Google's, because the default rewriter is \(defaultRewriter). A rewrite costs a few cents.")
                .padding(.bottom, 14)
            Box {
                HStack {
                    Text("Provider")
                    Spacer()
                    Picker("Provider", selection: $provider) {
                        ForEach(Providers.builtIn, id: \.self) { Text(Providers.name($0)).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                .padding(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
                Divider().padding(.horizontal, 12)
                HStack {
                    Text("Key")
                    Spacer()
                    SecureField("API key", text: $key).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 290)
                }
                .padding(EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12))
                if checker.state != .empty || saved {
                    Divider().padding(.horizontal, 12)
                    HStack {
                        KeyStatus(state: checker.state)
                        Spacer()
                        if saved {
                            Label("Saved in your Keychain", systemImage: "lock.fill").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(EdgeInsets(top: 9, leading: 12, bottom: 9, trailing: 12))
                }
            }
            .padding(.trailing, 20)
            Prose(Providers.advice(provider)).padding(.top, 12)
            if let page = Providers.keyPage(provider) {
                Link(destination: page) {
                    HStack(spacing: 3) {
                        Text("Get a Key from \(Providers.name(provider))")
                        Image(systemName: "arrow.up.right").font(.system(size: 10))
                    }
                }
                .foregroundStyle(Color.brandInk).padding(.top, 8)
            }
        }
        .onAppear { ready = !engine.providersWithKeys.isEmpty || !Keychain.stored().isEmpty }
        .onChange(of: engine.providersWithKeys) { _, keys in ready = !keys.isEmpty }
        .onChange(of: provider) { saved = false }
        .task(id: key + provider) {
            saved = false
            await checker.check(key, provider: provider, engine: engine)
            guard checker.state == .works, !Task.isCancelled else { return }
            saved = (try? await engine.setKey(key.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider)) != nil
            if saved { engine.keyChecks[provider] = KeyCheck(ok: true) }
        }
    }

    private var defaultRewriter: String {
        engine.settings.rewriter.map(\.displayName) ?? "a Gemini model"
    }
}

private struct GuidancePage: View {
    let engine: Engine
    @Binding var ready: Bool
    @State private var status = GuidesStatus(state: "running")
    @State private var attempt = 0

    var body: some View {
        let labs = status.labs ?? []
        let done = labs.reduce(0) { $0 + $1.done }
        let total = labs.reduce(0) { $0 + $1.total }
        VStack(alignment: .leading, spacing: 0) {
            Heading(title: "Install the guidance library", symbol: "books.vertical")
            Prose("Each provider publishes a guide to prompting its models. The library keeps those pages word for word and updates them when a provider changes one.")
                .padding(.bottom, 14)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    if status.state == "failed" {
                        Label(status.error ?? "The download failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.bad).lineLimit(1)
                        Spacer()
                        Button("Try Again") { attempt += 1 }
                    } else {
                        Text(status.state == "done" ? "Installed" : "Downloading").fontWeight(.medium)
                        Spacer()
                        if total > 0 { Text(status.state == "done" ? "\(total) pages" : "\(done) of \(total) pages").foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                .padding(.bottom, 7)
                if total == 0, status.state == "running" {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView(value: Double(done), total: Double(max(total, 1))).progressViewStyle(.linear)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 28), GridItem(.flexible())], spacing: 0) {
                    ForEach(labs) { lab in
                        VStack(spacing: 0) {
                            Divider()
                            HStack(spacing: 8) {
                                Text(lab.shortName).foregroundStyle(lab.done > 0 ? .primary : .secondary).lineLimit(1)
                                Spacer()
                                if lab.total > 0, lab.done >= lab.total {
                                    Text("\(lab.total) pages").foregroundStyle(.secondary)
                                    Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.good)
                                } else {
                                    ProgressView(value: Double(lab.done), total: Double(max(lab.total, 1))).frame(width: 64)
                                    Text("\(lab.done) of \(lab.total)").foregroundStyle(.secondary).frame(minWidth: 44, alignment: .trailing)
                                }
                            }
                            .font(.system(size: 12)).monospacedDigit().frame(height: 26)
                        }
                    }
                }
                .padding(.top, 14)
            }
            .padding(.trailing, 20)
        }
        .task(id: attempt) {
            ready = false
            try? await engine.installGuides()
            repeat {
                try? await Task.sleep(for: .milliseconds(400))
                if let latest = try? await engine.guidesStatus() { status = latest }
            } while !Task.isCancelled && status.state == "running"
            ready = status.state == "done" || (status.pages ?? 0) > 0
        }
    }
}

private struct TryItPage: View {
    let engine: Engine
    let rewriter: Rewriter
    @Binding var ready: Bool
    @State private var text = "okay so I need help planning a team offsite, um, it's for like twelve people, probably two days in March, and we don't have a huge budget so maybe around four thousand dollars total. oh and two people are vegetarian. actually make it eleven people, Sam can't come. I want a few options for where to go that are within a couple of hours of Chicago, and don't book anything, just give me options with rough costs"
    @State private var targets: [Target] = []
    @State private var lab = "anthropic"
    @State private var rewritten = false
    @State private var box = FrameReader.Reference()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Try it").font(.system(size: 22, weight: .bold)).padding(EdgeInsets(top: -10, leading: 0, bottom: 6, trailing: 0))
            HStack(spacing: 6) {
                Text("Press")
                Keycap(HotkeyAction.rewrite.shortcut.display)
                Text("(\(HotkeyAction.rewrite.shortcut.spoken)) to rewrite this for")
                Picker("Target", selection: $lab) {
                    ForEach(targets, id: \.lab) { Text($0.model).tag($0.lab) }
                }
                .labelsHidden().fixedSize()
            }
            .font(.system(size: 13)).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(size: 13)).lineSpacing(4).scrollContentBackground(.hidden)
                .padding(EdgeInsets(top: 10, leading: 9, bottom: 10, trailing: 9))
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.17), lineWidth: 1))
                .background(FrameReader(reference: box))
                .frame(height: 190)
                .padding(EdgeInsets(top: 38, leading: 0, bottom: 0, trailing: 20))
            if rewritten {
                HStack(spacing: 6) {
                    ForEach(HotkeyAction.allCases, id: \.self) { action in
                        Keycap(action.shortcut.display)
                        Text(action == .rewrite ? "Rewrite" : action.title).padding(.trailing, 10)
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 16)
            }
        }
        .task {
            ready = rewritten
            for lab in Providers.builtIn.reversed() {
                let request = Engine.RewriteRequest(text: "", surface: Surface(), modelLabel: "", context: "", lab: lab)
                if let reply = try? await engine.target(request) { targets.append(reply.target) }
            }
        }
        .onAppear {
            rewriter.tryIt = TryIt(
                text: { text }, setText: { text = $0 }, lab: { lab },
                modelKey: { targets.first { $0.lab == lab }?.modelKey }, frame: { box.screenFrame },
                finished: {
                    rewritten = true
                    ready = true
                })
        }
        .onDisappear { rewriter.tryIt = nil }
    }
}

private struct Keycap: View {
    let keys: String
    init(_ keys: String) { self.keys = keys }
    var body: some View {
        Text(keys).font(.system(size: 12)).kerning(0.5).foregroundStyle(.primary).padding(.horizontal, 4).frame(minWidth: 20, minHeight: 20)
            .background(.primary.opacity(0.085), in: RoundedRectangle(cornerRadius: 5))
    }
}

/// Reports a view's frame in screen coordinates, to place the capsule above it.
private struct FrameReader: NSViewRepresentable {
    final class Reference {
        weak var view: NSView?
        var screenFrame: CGRect? {
            guard let view, let window = view.window, window.isVisible else { return nil }
            return window.convertToScreen(view.convert(view.bounds, to: nil))
        }
    }

    let reference: Reference
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        reference.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
