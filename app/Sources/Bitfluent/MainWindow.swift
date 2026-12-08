import Charts
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The window: History, Stats and the six Settings panes, chosen in the sidebar.
struct MainView: View {
    @Bindable var model: WindowModel
    let engine: Engine
    @State private var history: HistoryStore

    init(model: WindowModel, engine: Engine) {
        self.model = model
        self.engine = engine
        _history = State(initialValue: HistoryStore(engine: engine))
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.pane }, set: { if let pane = $0 { model.pane = pane } })) {
                ForEach([Pane.history, .stats]) { row($0) }
                Section("Settings") {
                    ForEach(Pane.allCases.filter(\.isSetting)) { row($0) }
                }
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(208)
        } detail: {
            Group {
                switch model.pane {
                case .history: HistoryView(store: history, engine: engine)
                case .stats: StatsView(store: history)
                case .general: GeneralPane(engine: engine, history: history)
                case .rewriter: RewriterPane(engine: engine, model: model)
                case .apps: AppsPane(engine: engine)
                case .shortcuts: ShortcutsPane()
                case .keys: KeysPane(engine: engine, model: model)
                case .guidance: GuidancePane(engine: engine)
                }
            }
            .navigationTitle(model.pane.title)
            .toolbar {
                // Keeps the title bar the same height on panes that have no toolbar items of their own.
                ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 28) }.sharedBackgroundVisibility(.hidden)
            }
        }
        .task(id: engine.stats) { await history.load() }
    }

    private func row(_ pane: Pane) -> some View {
        Label(pane.title, systemImage: pane.symbol).tag(pane)
    }
}

/// Every history entry, newest first, loaded from the engine a page at a time.
@Observable
final class HistoryStore {
    private(set) var entries: [HistoryEntry] = []
    private(set) var loaded = false
    private let engine: Engine

    init(engine: Engine) { self.engine = engine }

    func load() async {
        var all: [HistoryEntry] = []
        while true {
            guard let page = try? await engine.history(limit: 500, before: all.last?.id) else {
                if all.isEmpty { return }  // the engine didn't answer: keep the list that's shown
                break
            }
            all += page
            if page.count < 500 { break }
        }
        entries = all
        loaded = true
    }
}

nonisolated extension HistoryEntry {
    /// The opening words shown in lists: the rewrite's, or the original's when the rewrite failed.
    var opening: String {
        (rewrite ?? original).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
    var day: Date { Calendar.current.startOfDay(for: time) }
    var wordsText: String { words.map { ok ? "\($0.original) → \($0.rewrite)" : "\($0.original)" } ?? "" }
    var timeText: String { latencyMs.map { Format.seconds(Double($0)) } ?? "" }
    var costText: String { costUsd.map(Format.dollars) ?? "" }
    var appName: String { app ?? "" }
    var wordCount: Int { words?.original ?? 0 }
    var latency: Int { latencyMs ?? 0 }
    var cost: Double { costUsd ?? 0 }

    /// "Today 9:39", "Sun 17:52", "14 Nov 11:02".
    var whenText: String {
        let clock = time.formatted(date: .omitted, time: .shortened)
        let days = Calendar.current.dateComponents([.day], from: day, to: Calendar.current.startOfDay(for: .now)).day ?? 0
        if days == 0 { return "Today \(clock)" }
        if days < 7 { return "\(time.formatted(.dateTime.weekday(.abbreviated))) \(clock)" }
        return "\(time.formatted(.dateTime.day().month(.abbreviated))) \(clock)"
    }
}

// MARK: - History

struct HistoryView: View {
    let store: HistoryStore
    let engine: Engine
    @State private var asTable = false  // always opens in the simple view
    @State private var app = ""
    @State private var target = ""
    @State private var search = ""
    @State private var open: String?
    @State private var selection: String?
    @State private var sort = [KeyPathComparator(\HistoryEntry.time, order: .reverse)]
    @SceneStorage("historyColumns") private var columns: TableColumnCustomization<HistoryEntry>

    private var shown: [HistoryEntry] {
        store.entries.filter { entry in
            (app.isEmpty || entry.app == app) && (target.isEmpty || entry.target == target)
                && (search.isEmpty || entry.original.localizedCaseInsensitiveContains(search)
                    || (entry.rewrite ?? "").localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        Group {
            if store.loaded && store.entries.isEmpty {
                ContentUnavailableView("No Rewrites Yet", systemImage: "clock.arrow.circlepath", description: Text("Select a prompt and press \(HotkeyAction.rewrite.shortcut.display)."))
            } else if asTable {
                table
            } else {
                list
            }
        }
        .searchable(text: $search)
        .onAppear { open = store.entries.first?.id }
        .onChange(of: store.entries.first?.id) { old, latest in if open == nil || open == old { open = latest } }
        .toolbar {
            if asTable {
                ToolbarItem { Button("Export…", action: export) }
            }
            ToolbarItem {
                Picker("View", selection: $asTable) {
                    Label("List", systemImage: "rectangle.grid.1x2").tag(false)
                    Label("Table", systemImage: "tablecells").tag(true)
                }
                .pickerStyle(.segmented)
            }
            ToolbarItem { filter("All Apps", $app, Set(store.entries.compactMap(\.app))) }
            ToolbarItem { filter("All Targets", $target, Set(store.entries.map(\.target))) }
        }
    }

    private func filter(_ all: String, _ selection: Binding<String>, _ values: Set<String>) -> some View {
        Picker(all, selection: selection) {
            Text(all).tag("")
            Divider()
            ForEach(values.filter { !$0.isEmpty }.sorted(), id: \.self) { Text($0).tag($0) }
        }
        .frame(maxWidth: 150)
    }

    // One line per rewrite; opening a line shows the original beside the rewrite.
    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let days = Dictionary(grouping: shown, by: \.day)
                ForEach(days.keys.sorted(by: >), id: \.self) { day in
                    Text(dayTitle(day)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(EdgeInsets(top: 12, leading: 10, bottom: 4, trailing: 10))
                    ForEach(days[day] ?? []) { entry in
                        HistoryRow(entry: entry, isOpen: open == entry.id) {
                            open = open == entry.id ? nil : entry.id
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 2, leading: 12, bottom: 12, trailing: 12))
        }
    }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    private var table: some View {
        let rows = shown.sorted(using: sort)
        let selected = rows.first { $0.id == selection } ?? rows.first
        return VStack(spacing: 0) {
            Table(rows, selection: $selection, sortOrder: $sort, columnCustomization: $columns) {
                TableColumn("When", value: \.time) { Text($0.whenText) }.width(min: 84, ideal: 96, max: 130).customizationID("when")
                TableColumn("App", value: \.appName) { Text($0.appName) }.width(min: 56, ideal: 64, max: 140).customizationID("app")
                TableColumn("Target", value: \.target) { Text($0.target) }.width(min: 80, ideal: 104, max: 160).customizationID("target")
                TableColumn("Rewriter", value: \.rewriter) { Text($0.rewriter) }.width(min: 80, ideal: 96, max: 160).customizationID("rewriter")
                TableColumn("Words", value: \.wordCount) { Text($0.wordsText).monospacedDigit() }.width(min: 56, ideal: 64, max: 90).alignment(.trailing).customizationID("words")
                TableColumn("Time", value: \.latency) { Text($0.timeText).monospacedDigit() }.width(min: 40, ideal: 46, max: 70).alignment(.trailing).customizationID("time")
                TableColumn("Cost", value: \.cost) { Text($0.costText).monospacedDigit() }.width(min: 40, ideal: 48, max: 70).alignment(.trailing).customizationID("cost")
                TableColumn("Original") { Text($0.original.replacingOccurrences(of: "\n", with: " ")) }
                    .defaultVisibility(.hidden).customizationID("original")
                TableColumn("Rewrite") { entry in
                    Text(entry.ok ? entry.opening : entry.error ?? "").foregroundStyle(entry.ok ? .primary : .secondary)
                }
                .width(min: 80, ideal: 112, max: .infinity).customizationID("rewrite")
            }
            .onAppear { selection = selection ?? rows.first?.id }
            Divider()
            if let selected {
                ScrollView { BeforeAfter(entry: selected).padding(EdgeInsets(top: 10, leading: 24, bottom: 12, trailing: 24)) }
                    .frame(height: 182)
                Divider()
            }
            HStack(spacing: 18) {
                Text("Today: \(Format.rewrites(engine.stats.today.count)), \(Format.dollars(engine.stats.today.costUsd ?? 0))")
                Text("Last 30 days: \(Format.rewrites(engine.stats.last30Days.count)), \(Format.dollars(engine.stats.last30Days.costUsd ?? 0))")
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 26)
            .background(.bar)
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Bitfluent History.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        func cell(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var lines = ["When,App,Target,Rewriter,Words in,Words out,Seconds,Cost (USD),Original,Rewrite"]
        for e in shown.sorted(using: sort) {
            lines.append([
                e.time.ISO8601Format(), cell(e.appName), cell(e.target), cell(e.rewriter), "\(e.words?.original ?? 0)", "\(e.words?.rewrite ?? 0)",
                e.latencyMs.map { String(format: "%.1f", Double($0) / 1000) } ?? "", e.costUsd.map { String(format: "%.4f", $0) } ?? "",
                cell(e.original), cell(e.rewrite ?? ""),
            ].joined(separator: ","))
        }
        do {
            try lines.joined(separator: "\r\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let isOpen: Bool
    var toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 10) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary).frame(width: 10)
                    Text(entry.time.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary).monospacedDigit()
                        .fixedSize().frame(minWidth: 40, alignment: .leading)
                    if !entry.ok { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.caution).font(.system(size: 11)) }
                    Text(entry.opening).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.target).foregroundStyle(.secondary).lineLimit(1)
                }
                .fontWeight(isOpen ? .semibold : .regular)
                .padding(.horizontal, 10).frame(height: 30)
                .background(.primary.opacity(hovering ? 0.045 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            if isOpen {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text(meta).font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer()
                        if let rewrite = entry.rewrite { Button("Copy Rewrite") { Clipboard.copy(rewrite) } }
                        Button("Copy Original") { Clipboard.copy(entry.original) }
                    }
                    .controlSize(.small)
                    .padding(EdgeInsets(top: 6, leading: 0, bottom: 8, trailing: 0))
                    BeforeAfter(entry: entry)
                }
                .padding(EdgeInsets(top: 4, leading: 14, bottom: 14, trailing: 14))
                .background(.primary.opacity(0.028), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
                .padding(EdgeInsets(top: 2, leading: 30, bottom: 8, trailing: 10))
            }
        }
    }

    private var meta: String {
        var parts: [String] = []
        if !entry.appName.isEmpty { parts.append("In \(entry.appName)") }
        if !entry.rewriter.isEmpty { parts.append("Rewriter: \(entry.rewriter)") }
        parts += [entry.timeText, entry.costText].filter { !$0.isEmpty }
        return parts.joined(separator: "  ·  ")
    }
}

/// The original beside the rewrite.
private struct BeforeAfter: View {
    let entry: HistoryEntry

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 24, verticalSpacing: 5) {
            GridRow {
                Text("Original")
                Text(entry.ok ? "Rewrite" : "Not rewritten")
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            GridRow {
                Text(entry.original).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Text(entry.rewrite ?? entry.error ?? "").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 13)).lineSpacing(3).textSelection(.enabled)
        }
    }
}

// MARK: - Stats

struct StatsView: View {
    let store: HistoryStore
    @State private var range = Range.month
    @State private var grouping = Grouping.target

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today", week = "7 Days", month = "30 Days", all = "All"
        var id: String { rawValue }
        var days: Int? { [.today: 1, .week: 7, .month: 30][self] }
    }

    enum Grouping: String, CaseIterable, Identifiable {
        case target = "Target", rewriter = "Rewriter", app = "App"
        var id: String { rawValue }
        func name(_ entry: HistoryEntry) -> String {
            let name = switch self {
            case .target: entry.target
            case .rewriter: entry.rewriter
            case .app: entry.appName
            }
            return name.isEmpty ? "Unknown" : name
        }
    }

    private struct Total: Identifiable {
        var id: String
        var count = 0, cost = 0.0, time = 0.0, timed = 0
        var averageCost: String { count > 0 ? Format.cents(cost / Double(count)) : "–" }
        var averageTime: String { timed > 0 ? Format.seconds(time / Double(timed)) : "–" }
        mutating func add(_ entry: HistoryEntry) {
            cost += entry.cost
            guard entry.ok else { return }
            count += 1
            if let ms = entry.latencyMs {
                time += Double(ms)
                timed += 1
            }
        }
    }

    private var entries: [HistoryEntry] {
        guard let days = range.days else { return store.entries }
        let start = Calendar.current.date(byAdding: .day, value: 1 - days, to: Calendar.current.startOfDay(for: .now)) ?? .now
        return store.entries.filter { $0.time >= start }
    }

    var body: some View {
        let entries = entries
        let total = entries.reduce(into: Total(id: "")) { $0.add($1) }
        let groups = Dictionary(grouping: entries, by: grouping.name)
            .map { name, rows in rows.reduce(into: Total(id: name)) { $0.add($1) } }
            .sorted { ($0.count, $0.id) > ($1.count, $1.id) }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 0) {
                    figure("Rewrites", "\(total.count)")
                    figure("Cost", Format.dollars(total.cost))
                    figure("Average cost", total.averageCost)
                    figure("Average time", total.averageTime)
                }
                .background(.primary.opacity(0.028), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 10) {
                    Text(range == .today ? "Cost per hour" : "Cost per day").fontWeight(.semibold).padding(.leading, 2)
                    chart(entries)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("By \(grouping.rawValue.lowercased())").fontWeight(.semibold).padding(.leading, 2)
                        Spacer()
                        Picker("Group by", selection: $grouping) {
                            ForEach(Grouping.allCases) { Text("Group by \($0.rawValue)").tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    VStack(spacing: 0) {
                        tableRow(grouping.rawValue, "Rewrites", "Average time", "Average cost", "Cost")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        Divider()
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                            tableRow(group.id, "\(group.count)", group.averageTime, group.averageCost, Format.dollars(group.cost))
                                .font(.system(size: 12)).monospacedDigit()
                                .background(.primary.opacity(index % 2 == 1 ? 0.028 : 0))
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 4, leading: 20, bottom: 20, trailing: 20))
        }
        .toolbar {
            ToolbarItem {
                Picker("Range", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private func tableRow(_ name: String, _ count: String, _ time: String, _ average: String, _ cost: String) -> some View {
        HStack(spacing: 0) {
            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(count).frame(width: 110, alignment: .trailing)
            Text(time).frame(width: 130, alignment: .trailing)
            Text(average).frame(width: 130, alignment: .trailing)
            Text(cost).frame(width: 110, alignment: .trailing)
        }
        .padding(.horizontal, 10).frame(height: 26)
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 11, leading: 14, bottom: 12, trailing: 14))
    }

    private func chart(_ entries: [HistoryEntry]) -> some View {
        let unit: Calendar.Component = range == .today ? .hour : .day
        let calendar = Calendar.current
        let costs = Dictionary(grouping: entries) { calendar.dateInterval(of: unit, for: $0.time)?.start ?? $0.time }
            .mapValues { $0.reduce(0) { $0 + $1.cost } }
        let today = calendar.startOfDay(for: .now)
        let first = range.days.map { calendar.date(byAdding: .day, value: 1 - $0, to: today) ?? today } ?? (costs.keys.min() ?? today)
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        return Chart(costs.sorted { $0.key < $1.key }, id: \.key) { slot, cost in
            BarMark(x: .value("When", slot, unit: unit), y: .value("Cost", cost))
                .foregroundStyle(Color.brand)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3.5, topTrailingRadius: 3.5))
        }
        .chartXScale(domain: first...end)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel { if let cost = value.as(Double.self) { Text(Format.dollars(cost)) } }
            }
        }
        .frame(height: 164)
    }
}
