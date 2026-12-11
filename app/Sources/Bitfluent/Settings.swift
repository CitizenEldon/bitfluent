import AppKit
import Observation
import ServiceManagement
import SwiftUI

// MARK: - General

struct GeneralPane: View {
    let engine: Engine
    let history: HistoryStore
    @AppStorage("askBeforeRewriting") private var askFirst = true
    @AppStorage("detailedCapsule") private var detailed = false
    @State private var startAtLogin = SMAppService.mainApp.status == .enabled
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section {
                Toggle("Start Bitfluent at login", isOn: $startAtLogin)
                    .onChange(of: startAtLogin) { _, on in
                        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                        startAtLogin = SMAppService.mainApp.status == .enabled
                    }
            }
            Section("When the model can't be read") {
                Picker("When the model can't be read", selection: $askFirst) {
                    Text("Ask before rewriting").tag(true)
                    Text("Rewrite for the app's usual model").tag(false)
                }
                .pickerStyle(.radioGroup).labelsHidden()
            }
            Section("Capsule") {
                Toggle("Show the target, rewriter, time, cost and word count", isOn: $detailed)
            }
            Section {
                Picker("Keep rewrites for", selection: Binding(
                    get: { engine.settings.historyKeepDays ?? 0 },
                    set: { days in
                        var settings = engine.settings
                        settings.historyKeepDays = days
                        Task {
                            try? await engine.save(settings)
                            await history.load()
                        }
                    })
                ) {
                    ForEach([30, 90, 365], id: \.self) { Text($0 == 365 ? "1 year" : "\($0) days").tag($0) }
                    if let days = engine.settings.historyKeepDays, ![0, 30, 90, 365].contains(days) { Text("\(days) days").tag(days) }
                    Text("Forever").tag(0)
                }
            } header: {
                Text("History")
            } footer: {
                HStack {
                    Spacer()
                    Button("Clear History…") { confirmingClear = true }.disabled(history.entries.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear all history?", isPresented: $confirmingClear) {
            Button("Clear History", role: .destructive) {
                Task {
                    try? await engine.clearHistory()
                    await history.load()
                }
            }
        } message: {
            Text("Every original and rewrite is deleted from this Mac. This can't be undone.")
        }
    }
}

// MARK: - Rewriter

/// The models each provider offers, for the Rewriter pop-up.
@Observable
final class ModelCatalog {
    private(set) var models: [String: ModelsReply] = [:]
    private(set) var loading = false

    /// Asks each provider for its current models; Refresh calls it again.
    func load(_ engine: Engine) async {
        loading = true
        defer { loading = false }
        for provider in Providers.all(engine.settings) {
            if let reply = try? await engine.models(provider: provider) { models[provider] = reply }
        }
    }

    func info(_ id: String) -> ModelInfo? {
        for reply in models.values {
            let lists = [reply.suggested, reply.all, reply.older ?? [], reply.dated ?? []]
            if let hit = lists.lazy.compactMap({ $0.first { $0.id == id } }).first { return hit }
        }
        return nil
    }

    func name(_ id: String) -> String { info(id)?.displayName ?? ModelNames.pretty(id) }
    func provider(of id: String) -> String? {
        models.first { $0.value.suggested.contains { $0.id == id } || $0.value.all.contains { $0.id == id } }?.key
    }
}

struct RewriterPane: View {
    let engine: Engine
    let model: WindowModel
    @State private var catalog = ModelCatalog()

    private var fallback: RewriterChoice { engine.settings.rewriter ?? RewriterChoice() }
    private var rules: [RewriterRule] { engine.settings.rules }
    private var targets: [RuleOption] { engine.settings.targets ?? [] }
    private var places: [RuleOption] { engine.settings.places ?? [] }
    private var labs: [String] {
        targets.compactMap(\.lab).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    var body: some View {
        Form {
            Section("Default rewriter") {
                LabeledContent("Model") {
                    HStack(spacing: 6) {
                        popUp(fallback.model) { setDefault(model: $0) }
                        Button { Task { await catalog.load(engine) } } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 16, height: 16)
                        }
                        .buttonStyle(.borderless)
                        .disabled(catalog.loading)
                        .opacity(catalog.loading ? 0.4 : 1)
                        .help("Refresh the model list from each provider")
                        .accessibilityLabel("Refresh Model List")
                    }
                }
                let info = catalog.info(fallback.model)
                let efforts = info?.efforts ?? []
                if !efforts.isEmpty {
                    Picker("Effort", selection: Binding(
                        get: { Effort.shown(fallback.effort, of: info) },
                        set: { saveDefault(RewriterChoice(model: fallback.model, effort: $0)) })
                    ) {
                        ForEach(efforts, id: \.self) { Text(Effort.name($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Text(usage).foregroundStyle(.secondary)
            }
            Section {
                if rules.isEmpty {
                    Text("No rules yet. Every prompt uses the default rewriter.").foregroundStyle(.secondary)
                }
                ForEach(rules) { rule in ruleRow(rule) }
                HStack {
                    Menu("Add Rule…") {
                        Section("Prompts going to") {
                            ForEach(labs, id: \.self) { lab in
                                Menu("\(Providers.name(lab)) Models") {
                                    Button("Any \(Providers.name(lab)) Model") { add("lab:" + lab) }.disabled(isFull("lab:" + lab))
                                    Divider()
                                    ForEach(targets.filter { $0.lab == lab }) { target in
                                        Button(target.name) { add(target.id) }.disabled(isFull(target.id))
                                    }
                                }
                            }
                        }
                    }
                    .fixedSize()
                    Spacer()
                }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Rules")
                    Text("Use a different rewriter for prompts going to a particular model, or to that model in one app. The most specific rule wins.")
                        .font(.callout).fontWeight(.regular).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: engine.providersWithKeys) { await catalog.load(engine) }
    }

    /// One rule, read as a sentence: prompts going to [model] [in app] are rewritten with [model] [effort].
    private func ruleRow(_ rule: RewriterRule) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Prompts going to").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                HStack(spacing: 6) {
                    targetMenu(rule)
                    Picker("Where", selection: appBinding(rule)) {
                        Text("in any app").tag("")
                        Divider()
                        ForEach(places) { place in
                            Text("in \(place.name)").tag(place.id)
                                .selectionDisabled(place.id != rule.app && taken(rule.target, place.id))
                        }
                    }
                    .labelsHidden().fixedSize()
                    Spacer(minLength: 0)
                    Button { remove(rule) } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .help("Remove this rule").accessibilityLabel("Remove the rule for \(targetName(rule.target))")
                }
            }
            GridRow {
                Text("are rewritten by").foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    popUp(rule.model) { setRule(rule, model: $0) }
                    let info = catalog.info(rule.model)
                    let efforts = info?.efforts ?? []
                    if !efforts.isEmpty {
                        Picker("Effort", selection: Binding(
                            get: { Effort.shown(rule.effort, of: info) },
                            set: { effort in update(rule) { $0.effort = effort } })
                        ) {
                            ForEach(efforts, id: \.self) { Text("\(Effort.name($0)) effort").tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// The model (or lab) a rule is for, changeable in place.
    private func targetMenu(_ rule: RewriterRule) -> some View {
        Menu(targetName(rule.target)) {
            ForEach(labs, id: \.self) { lab in
                Menu("\(Providers.name(lab)) Models") {
                    targetButton("Any \(Providers.name(lab)) Model", "lab:" + lab, rule)
                    Divider()
                    ForEach(targets.filter { $0.lab == lab }) { target in targetButton(target.name, target.id, rule) }
                }
            }
        }
        .fixedSize()
        .accessibilityLabel("Prompts going to \(targetName(rule.target))")
    }

    private func targetButton(_ title: String, _ target: String, _ rule: RewriterRule) -> some View {
        Toggle(title, isOn: Binding(get: { rule.target == target }, set: { on in if on { update(rule) { $0.target = target } } }))
            .disabled(target != rule.target && taken(target, rule.app))
    }

    /// Every place already has a rule for this target.
    private func isFull(_ target: String) -> Bool {
        ([""] + places.map(\.id)).allSatisfy { taken(target, $0) }
    }

    private var usage: String {
        guard let bucket = engine.stats.byRewriter?.first(where: { $0.name == fallback.model }), bucket.count > 0,
            let time = bucket.avgLatencyMs, let cost = bucket.avgCostUsd
        else { return "No rewrites with this model yet" }
        return "With this model, your last 30 days averaged \(Format.seconds(time)) and \(Format.cents(cost)) a rewrite"
    }

    private func targetName(_ target: String) -> String {
        if target.hasPrefix("lab:") { return "Any \(Providers.name(String(target.dropFirst(4)))) model" }
        return targets.first { $0.id == target }?.name ?? ModelNames.pretty(target)
    }

    private func taken(_ target: String, _ app: String) -> Bool {
        rules.contains { $0.target == target && $0.app == app }
    }

    private func popUp(_ selected: String, onSelect: @escaping (String) -> Void) -> some View {
        ModelPopUp(
            selected: selected, models: catalog.models, withKeys: engine.providersWithKeys,
            customName: engine.settings.customProvider?.name, onSelect: onSelect,
            onAddKey: { provider in
                model.addKeyFor = provider
                model.pane = .keys
            }
        )
        .fixedSize()
    }

    /// The model's effort: the current one if the new model has it, else the model's default.
    private func choice(_ id: String, keeping current: String?) -> RewriterChoice {
        let info = catalog.info(id)
        let efforts = info?.efforts ?? []
        let effort = efforts.isEmpty ? nil : current.flatMap { efforts.contains($0) ? $0 : nil } ?? info?.defaultEffort ?? efforts.first
        return RewriterChoice(model: id, effort: effort)
    }

    /// Starred models are known to work; anything else gets one test call before it's saved.
    private func checked(_ choice: RewriterChoice, then save: @escaping (RewriterChoice) -> Void) {
        Task {
            if !(catalog.models.values.contains { $0.suggested.contains { $0.id == choice.model } }) {
                let check = await engine.checkModel(choice.model, effort: choice.effort)
                guard check.ok else {
                    let alert = NSAlert()
                    alert.messageText = "\(ModelNames.pretty(choice.model)) can't be used for rewriting"
                    alert.informativeText = check.error ?? "The provider refused the test request."
                    alert.runModal()
                    return
                }
            }
            save(choice)
        }
    }

    private func setDefault(model id: String) {
        checked(choice(id, keeping: fallback.effort)) { saveDefault($0) }
    }

    private func saveDefault(_ choice: RewriterChoice) {
        var settings = engine.settings
        settings.rewriter = choice
        save(settings, model: choice.model)
    }

    private func setRule(_ rule: RewriterRule, model id: String) {
        checked(choice(id, keeping: rule.effort)) { picked in
            update(rule) {
                $0.model = picked.model
                $0.effort = picked.effort
            }
        }
    }

    private func appBinding(_ rule: RewriterRule) -> Binding<String> {
        Binding(get: { rule.app }, set: { app in update(rule) { $0.app = app } })
    }

    /// Changes one rule and saves the settings.
    private func update(_ rule: RewriterRule, _ change: (inout RewriterRule) -> Void) {
        var settings = engine.settings
        guard let index = settings.rules.firstIndex(where: { $0.id == rule.id }) else { return }
        change(&settings.rules[index])
        save(settings, model: settings.rules[index].model)
    }

    /// A new rule starts with the default rewriter, in any app (or the first free place).
    private func add(_ target: String) {
        guard let app = ([""] + places.map(\.id)).first(where: { !taken(target, $0) }) else { return }
        var settings = engine.settings
        settings.rules.append(RewriterRule(target: target, app: app, model: fallback.model, effort: fallback.effort))
        save(settings, model: fallback.model)
    }

    private func remove(_ rule: RewriterRule) {
        var settings = engine.settings
        settings.rules.removeAll { $0.id == rule.id }
        save(settings, model: nil)
    }

    private func save(_ settings: EngineSettings, model: String?) {
        var settings = settings
        if let model, catalog.provider(of: model) == "custom" { settings.customProvider?.model = model }
        Task {
            try? await engine.save(settings)
            await engine.refresh()
        }
    }
}

/// The model pop-up: starred suggestions first, each provider's full list one level down, then the
/// providers that still need a key.
struct ModelPopUp: NSViewRepresentable {
    var selected: String
    var models: [String: ModelsReply]
    var withKeys: Set<String>
    var customName: String?
    var onSelect: (String) -> Void
    var onAddKey: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.autoenablesItems = false
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.button = button
        let menu = NSMenu()
        let providers = (Providers.builtIn + ["custom"]).filter { models[$0] != nil }
        let keyed = providers.filter(withKeys.contains)
        let starred = Set(providers.flatMap { models[$0]?.suggested.map(\.id) ?? [] })
        let names = Dictionary(providers.flatMap { models[$0]?.suggested ?? [] }.map { ($0.id, $0.displayName) }) { a, _ in a }

        let listed = Dictionary(providers.flatMap { models[$0]?.all ?? [] }.map { ($0.id, $0.displayName) }) { a, _ in a }
        func item(_ id: String, name: String? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: name ?? names[id] ?? listed[id] ?? ModelNames.pretty(id), action: #selector(Coordinator.pick), keyEquivalent: "")
            item.target = coordinator
            item.representedObject = id
            item.state = id == selected ? .on : .off
            if starred.contains(id) {
                item.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: "Suggested")?
                    .withSymbolConfiguration(.init(pointSize: 10, weight: .regular).applying(.init(paletteColors: [NSColor(Color.caution)])))
            }
            return item
        }

        let suggested = keyed.flatMap { models[$0]?.suggested.map(\.id) ?? [] }
        var current: NSMenuItem?
        if !suggested.contains(selected) {
            current = item(selected)
            menu.addItem(current!)
            menu.addItem(.separator())
        }
        if !suggested.isEmpty {
            menu.addItem(.sectionHeader(title: "Suggested"))
            for id in suggested {
                let entry = item(id)
                if id == selected { current = entry }
                menu.addItem(entry)
            }
            menu.addItem(.separator())
        }
        for provider in keyed {
            let all = models[provider]?.all.map(\.id) ?? []
            let holder = NSMenuItem(title: "All \(Providers.name(provider, custom: customName)) Models", action: nil, keyEquivalent: "")
            holder.submenu = NSMenu()
            for id in all.isEmpty ? models[provider]?.suggested.map(\.id) ?? [] : all { holder.submenu?.addItem(item(id)) }
            let groups = [("Older Models", models[provider]?.older ?? []), ("Dated Versions", models[provider]?.dated ?? [])]
            if groups.contains(where: { !$0.1.isEmpty }) { holder.submenu?.addItem(.separator()) }
            for (title, group) in groups where !group.isEmpty {
                let groupHolder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                groupHolder.submenu = NSMenu()
                for model in group { groupHolder.submenu?.addItem(item(model.id, name: model.displayName)) }
                holder.submenu?.addItem(groupHolder)
            }
            menu.addItem(holder)
        }
        let missing = Providers.builtIn.filter { !withKeys.contains($0) }
        if !keyed.isEmpty, !missing.isEmpty { menu.addItem(.separator()) }
        for provider in missing {
            let add = NSMenuItem(title: "Add \(Providers.withArticle(Providers.name(provider))) Key…", action: #selector(Coordinator.pick), keyEquivalent: "")
            add.target = coordinator
            add.representedObject = "key:" + provider
            menu.addItem(add)
        }
        button.menu = menu
        button.select(current)
        coordinator.current = current
    }

    final class Coordinator: NSObject {
        var parent: ModelPopUp?
        weak var button: NSPopUpButton?
        var current: NSMenuItem?

        @objc func pick(_ sender: NSMenuItem) {
            guard let value = sender.representedObject as? String else { return }
            button?.select(current)  // the binding decides what shows as selected
            if value.hasPrefix("key:") { parent?.onAddKey(String(value.dropFirst(4))) } else { parent?.onSelect(value) }
        }
    }
}

// MARK: - Apps

struct AppsPane: View {
    let engine: Engine
    @State private var tester = AppTester()
    private let catalog = AppCatalog.shared

    var body: some View {
        Form {
            section("Desktop apps", .app, "macwindow")
            section("Terminals", .terminal, "terminal")
            section("Web chats", .web, "globe")
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem { Button("Test the Front App…") { tester.start(nil, engine: engine) } }
        }
        .sheet(isPresented: Binding(get: { tester.waitingFor != nil }, set: { if !$0 { tester.cancel() } })) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Switch to \(tester.waitingFor ?? "") and click in its message box").font(.system(size: 15, weight: .semibold))
                Text("Bitfluent checks whether it can read the model and replace text there, then comes back. Nothing is sent to a model.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) { tester.cancel() }.controlSize(.large)
                }
                .padding(.top, 12)
            }
            .padding(20).frame(width: 440)
        }
        .alert("Test result", isPresented: Binding(get: { tester.report != nil }, set: { if !$0 { tester.report = nil } })) {
            Button("OK") { tester.report = nil }
        } message: {
            Text(tester.report ?? "")
        }
    }

    private func section(_ title: String, _ kind: AppEntry.Kind, _ symbol: String) -> some View {
        Section(title) {
            ForEach(catalog.entries.filter { $0.kind == kind }) { entry in
                HStack(spacing: 10) {
                    if kind == .app, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.id) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 26, height: 26).accessibilityHidden(true)
                    } else {
                        Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 26, height: 26)
                            .background(.primary.opacity(0.085), in: RoundedRectangle(cornerRadius: 6.5))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                        if let summary = entry.summary { Text(summary).font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if entry.builtIn || entry.tested != nil {
                        Text(entry.tested.map { "Tested here \($0.formatted(.dateTime.day().month(.abbreviated)))" } ?? "Built in")
                            .foregroundStyle(.secondary)
                        Image(systemName: entry.outcome == .failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(entry.outcome == .failed ? Color.caution : Color.good).font(.system(size: 15))
                    } else {
                        Text("Not tested").foregroundStyle(.secondary)
                        Button("Test…") { tester.start(entry, engine: engine) }
                    }
                }
            }
        }
    }
}

// MARK: - Shortcuts

struct ShortcutsPane: View {
    var body: some View {
        Form {
            Section {
                ForEach(HotkeyAction.allCases, id: \.self) { action in
                    LabeledContent {
                        ShortcutRecorder(action: action) { NotificationCenter.default.post(name: .shortcutsChanged, object: nil) }
                    } label: {
                        Text(action.title)
                        Text(action.shortcut.spoken)
                    }
                }
            } footer: {
                HStack {
                    Spacer()
                    Button("Restore Defaults") {
                        for action in HotkeyAction.allCases { UserDefaults.standard.removeObject(forKey: "shortcut." + action.rawValue) }
                        NotificationCenter.default.post(name: .shortcutsChanged, object: nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - API Keys

struct KeysPane: View {
    let engine: Engine
    @Bindable var model: WindowModel
    @State private var checking: Set<String> = []
    @State private var addingProvider = false

    private var providers: [String] { Providers.all(engine.settings) }
    private var keyed: [String] { providers.filter(engine.providersWithKeys.contains) }
    private func name(_ provider: String) -> String { Providers.name(provider, custom: engine.settings.customProvider?.name) }

    var body: some View {
        Form {
            Section {
                ForEach(providers, id: \.self) { provider in
                    let hasKey = engine.providersWithKeys.contains(provider)
                    HStack {
                        Text(name(provider))
                        Spacer()
                        if checking.contains(provider) {
                            ProgressView().controlSize(.small).accessibilityLabel("Checking")
                        } else if hasKey, let check = engine.keyChecks[provider] {
                            Label(check.ok ? "Works" : "Not accepted", systemImage: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 12)).foregroundStyle(check.ok ? Color.good : Color.bad).help(check.error ?? "")
                        }
                        Button(hasKey ? "Replace…" : "Add Key…") { model.addKeyFor = provider }
                    }
                    .contextMenu {
                        if hasKey { Button("Remove Key") { remove(provider) } }
                        if provider == "custom" { Button("Remove \(name(provider))") { removeCustom() } }
                    }
                }
            } footer: {
                HStack {
                    Text("Keys are kept in your Keychain and used only for rewriting.").foregroundStyle(.secondary)
                    Spacer()
                    if !keyed.isEmpty { Button("Check Keys") { checkAll() }.disabled(!checking.isEmpty) }
                    if engine.settings.customProvider == nil { Button("Add Another Provider…") { addingProvider = true } }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: Binding(get: { model.addKeyFor.map(SheetProvider.init) }, set: { model.addKeyFor = $0?.id })) { sheet in
            KeySheet(engine: engine, provider: sheet.id, name: name(sheet.id), replacing: engine.providersWithKeys.contains(sheet.id)) {
                model.addKeyFor = nil
            }
        }
        .sheet(isPresented: $addingProvider) { ProviderSheet(engine: engine) { addingProvider = false } }
    }

    /// Asks each provider, all at once, whether it accepts the saved key (one model-list call each).
    private func checkAll() {
        for provider in keyed {
            checking.insert(provider)
            Task {
                let reply = try? await engine.models(provider: provider)
                engine.keyChecks[provider] = reply.map { KeyCheck(ok: $0.error == nil, error: $0.error) }
                    ?? KeyCheck(ok: false, error: "Couldn't reach Bitfluent's engine.")
                checking.remove(provider)
            }
        }
    }

    private struct SheetProvider: Identifiable { var id: String }

    private func remove(_ provider: String) {
        Task { try? await engine.setKey(nil, provider: provider) }
    }

    private func removeCustom() {
        Task {
            var settings = engine.settings
            settings.customProvider = nil
            try? await engine.save(settings)
            try? await engine.setKey(nil, provider: "custom")
        }
    }
}

/// Checks a key with the provider a moment after typing stops.
@Observable
final class KeyChecker {
    enum State: Equatable { case empty, checking, works, failed(String) }
    private(set) var state = State.empty

    func check(_ key: String, provider: String, baseURL: String? = nil, engine: Engine) async {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            state = .empty
            return
        }
        state = .checking
        try? await Task.sleep(for: .milliseconds(600))
        if Task.isCancelled { return }
        let result = await engine.checkKey(provider: provider, key: key, baseURL: baseURL)
        if Task.isCancelled { return }
        state = result.ok ? .works : .failed(result.error ?? "The key wasn't accepted")
    }
}

struct KeyStatus: View {
    let state: KeyChecker.State

    var body: some View {
        switch state {
        case .empty: EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking the key…").foregroundStyle(.secondary)
            }
        case .works: Label("The key works", systemImage: "checkmark.circle.fill").foregroundStyle(Color.good)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.bad).lineLimit(2)
        }
    }
}

private struct KeySheet: View {
    let engine: Engine
    let provider: String
    let name: String
    let replacing: Bool
    var close: () -> Void
    @State private var key = ""
    @State private var checker = KeyChecker()
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(replacing ? "Replace the \(name) key" : "Add \(Providers.withArticle(name)) key").font(.system(size: 15, weight: .semibold))
            Text(Providers.advice(provider)).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .padding(EdgeInsets(top: 6, leading: 0, bottom: 14, trailing: 0))
            SecureField("API key", text: $key).labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large).onSubmit(save)
            HStack {
                if let saveError { KeyStatus(state: .failed(saveError)) } else { KeyStatus(state: checker.state) }
                Spacer()
                if let page = Providers.keyPage(provider) {
                    Link(destination: page) {
                        HStack(spacing: 3) {
                            Text("Get a Key from \(name)")
                            Image(systemName: "arrow.up.right").font(.system(size: 10))
                        }
                    }
                    .foregroundStyle(Color.brandInk)
                }
            }
            .frame(minHeight: 20).padding(.top, 10)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button(replacing ? "Replace Key" : "Add Key", action: save).keyboardShortcut(.defaultAction).disabled(checker.state != .works)
            }
            .controlSize(.large).padding(.top, 18)
        }
        .padding(EdgeInsets(top: 20, leading: 20, bottom: 16, trailing: 20))
        .frame(width: 440)
        .task(id: key) {
            await checker.check(key, provider: provider, baseURL: provider == "custom" ? engine.settings.customProvider?.baseUrl : nil, engine: engine)
        }
    }

    private func save() {
        guard checker.state == .works else { return }
        Task {
            do {
                try await engine.setKey(key.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider)
                engine.keyChecks[provider] = KeyCheck(ok: true)  // checked as it was typed
                close()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

private struct ProviderSheet: View {
    let engine: Engine
    var close: () -> Void
    @State private var name = ""
    @State private var address = ""
    @State private var key = ""
    @State private var checker = KeyChecker()
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add another provider").font(.system(size: 15, weight: .semibold))
            Text("For any service that accepts OpenAI-style requests.").foregroundStyle(.secondary)
                .padding(EdgeInsets(top: 6, leading: 0, bottom: 12, trailing: 0))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name")
                    TextField("Name", text: $name, prompt: Text("OpenRouter"))
                }
                GridRow {
                    Text("Address")
                    TextField("Address", text: $address, prompt: Text("https://openrouter.ai/api/v1")).font(.system(size: 12, design: .monospaced))
                }
                GridRow {
                    Text("Key")
                    SecureField("Key", text: $key)
                }
            }
            .labelsHidden().textFieldStyle(.roundedBorder)
            HStack {
                if let saveError { KeyStatus(state: .failed(saveError)) } else { KeyStatus(state: checker.state) }
                Spacer()
            }
            .frame(minHeight: 20).padding(.top, 10)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button("Add Provider", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.isBlank || checker.state != .works)
            }
            .controlSize(.large).padding(.top, 8)
        }
        .padding(EdgeInsets(top: 20, leading: 20, bottom: 16, trailing: 20))
        .frame(width: 440)
        .task(id: key + address) {
            guard URL(string: address)?.scheme?.hasPrefix("http") == true else { return }
            await checker.check(key, provider: "custom", baseURL: address, engine: engine)
        }
    }

    private func save() {
        Task {
            do {
                var settings = engine.settings
                settings.customProvider = CustomProvider(name: name.trimmingCharacters(in: .whitespaces), baseUrl: address, model: "")
                try await engine.save(settings)
                try await engine.setKey(key.trimmingCharacters(in: .whitespacesAndNewlines), provider: "custom")
                engine.keyChecks["custom"] = KeyCheck(ok: true)  // checked as it was typed
                close()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

// MARK: - Guidance

struct GuidancePane: View {
    let engine: Engine
    @State private var status = GuidesStatus()
    @State private var polling = 0

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "books.vertical").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 26, height: 26)
                        .background(.primary.opacity(0.085), in: RoundedRectangle(cornerRadius: 6.5))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(summary)
                        if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if status.state == "running" {
                        ProgressView().controlSize(.small)
                    } else if status.managedBy != "prompting-guides" {
                        Button((status.pages ?? 0) > 0 ? "Check Now" : "Install") {
                            Task {
                                try? await engine.installGuides()
                                polling += 1
                            }
                        }
                    }
                }
                if status.managedBy != "prompting-guides" {  // a shared library has its own updater
                    Toggle("Update when a provider changes a page", isOn: Binding(
                        get: { engine.settings.guidesAutoUpdate ?? true },
                        set: { on in
                            var settings = engine.settings
                            settings.guidesAutoUpdate = on
                            Task { try? await engine.save(settings) }
                        }))
                }
            }
            if let labs = status.labs, !labs.isEmpty {
                Section {
                    row("Provider", "Pages", "Last changed").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    ForEach(labs.sorted { ($0.total, $1.shortName) > ($1.total, $0.shortName) }) { lab in
                        if let pages = lab.pages, !pages.isEmpty {
                            DisclosureGroup {
                                ForEach(pages, id: \.self) { page in
                                    if let url = URL(string: page.url) {
                                        Link(page.title, destination: url).foregroundStyle(Color.brandInk).lineLimit(1)
                                            .help(page.url)
                                    }
                                }
                            } label: {
                                row(lab.shortName, "\(lab.total)", lab.changed?.formatted(.dateTime.day().month(.abbreviated)) ?? "")
                            }
                        } else {
                            row(
                                lab.shortName, lab.done < lab.total ? "\(lab.done) of \(lab.total)" : "\(lab.total)",
                                lab.changed?.formatted(.dateTime.day().month(.abbreviated)) ?? "")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task(id: polling) {
            repeat {
                if let latest = try? await engine.guidesStatus() { status = latest }
                try? await Task.sleep(for: .seconds(1))
            } while !Task.isCancelled && status.state == "running"
            await engine.refresh()
        }
    }

    private func row(_ provider: String, _ pages: String, _ changed: String) -> some View {
        HStack(spacing: 0) {
            Text(provider).frame(maxWidth: .infinity, alignment: .leading)
            Text(pages).monospacedDigit().frame(width: 90, alignment: .trailing)
            Text(changed).foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
        }
    }

    private var summary: String {
        guard let pages = status.pages ?? engine.health?.pack?.pages, pages > 0 else { return "The guidance library isn't installed" }
        guard let labs = engine.health?.pack?.labs else { return "\(pages) pages" }
        return "\(pages) pages from \(labs) providers"
    }

    private var detail: String? {
        if status.state == "failed" { return status.error }
        guard let date = status.generatedAt ?? engine.health?.pack?.generatedAt else { return nil }
        let clock = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Checked today at \(clock)" }
        if Calendar.current.isDateInYesterday(date) { return "Checked yesterday at \(clock)" }
        return "Checked \(date.formatted(.dateTime.day().month(.abbreviated))) at \(clock)"
    }
}
