import CryptoKit
import Foundation
import SwiftUI

// MARK: - Recurring Fixed Expenses (Req 4)
// Local-first JSON storage (Application Support/recurring_rules.json).
// Each (rule.id, periodKey) is generated at most ONCE — guaranteed anti-duplication.
// Missed periods while the app was closed are caught up automatically (bounded to 90 days)
// and summarized in a single local notification. Generated Tx records sync to ezBookkeeping.

enum RecurringFrequencyType: String, Codable, CaseIterable, Identifiable {
    case daily = "每天"
    case weekly = "每周"
    case monthly = "每月"
    var id: String { rawValue }
}

struct RecurringRule: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var amountCents: Int
    var type: TxType = .expense
    var category: String
    var frequency: RecurringFrequencyType = .monthly
    var weekday: Int = 2            // Gregorian Calendar weekday: 1=周日, 2=周一 ... 7=周六 (used when weekly)
    var dayOfMonth: Int = 1         // 1...31 (clamped to month's last day when e.g. 31 in Feb)
    var enabled: Bool = true
    var note: String = ""
    var startDate: Date = Date()
    var generatedPeriods: [String] = []   // Persisted set of generated period keys ("2026-12-21", "2026-W51", "2026-12")
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    var amountYuan: Double { Double(amountCents) / 100.0 }

    var scheduleDescription: String {
        switch frequency {
        case .daily:
            return "每天"
        case .weekly:
            let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            let idx = min(max(weekday, 1), 7)
            return "每\(names[idx])"
        case .monthly:
            return "每月 \(min(max(dayOfMonth, 1), 31)) 号"
        }
    }
}

struct RecurringGenerationOccurrence: Equatable {
    let periodKey: String
    let date: Date
}

enum RecurringEngine {
    static let maxCatchUpDays = 90

    static func shanghaiCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return cal
    }

    static func periodKey(for date: Date, frequency: RecurringFrequencyType, calendar: Calendar? = nil) -> String {
        let cal = calendar ?? shanghaiCalendar()
        let comps = cal.dateComponents([.year, .month, .day, .yearForWeekOfYear, .weekOfYear], from: date)
        switch frequency {
        case .daily:
            return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
        case .weekly:
            return String(format: "%04d-W%02d", comps.yearForWeekOfYear ?? 2026, comps.weekOfYear ?? 1)
        case .monthly:
            return String(format: "%04d-%02d", comps.year ?? 2026, comps.month ?? 1)
        }
    }

    /// Computes all due occurrences between `max(rule.startDate, now - 90d)` and `now` (inclusive)
    /// that have NOT yet been recorded in `rule.generatedPeriods`.
    static func dueOccurrences(for rule: RecurringRule, now: Date = Date(), calendar: Calendar? = nil) -> [RecurringGenerationOccurrence] {
        guard rule.enabled, rule.amountCents > 0 else { return [] }
        let cal = calendar ?? shanghaiCalendar()
        let todayStart = cal.startOfDay(for: now)
        let ruleStart = cal.startOfDay(for: rule.startDate)
        let lookbackStart = cal.date(byAdding: .day, value: -(maxCatchUpDays - 1), to: todayStart) ?? todayStart
        let scanStart = max(ruleStart, lookbackStart)
        guard scanStart <= todayStart else { return [] }

        let alreadyGenerated = Set(rule.generatedPeriods)
        var occurrences: [RecurringGenerationOccurrence] = []

        switch rule.frequency {
        case .daily:
            var cursor = scanStart
            while cursor <= todayStart {
                let key = periodKey(for: cursor, frequency: .daily, calendar: cal)
                if !alreadyGenerated.contains(key) {
                    let triggerDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: cursor) ?? cursor
                    occurrences.append(RecurringGenerationOccurrence(periodKey: key, date: triggerDate))
                }
                guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = next
            }

        case .weekly:
            let targetWeekday = min(max(rule.weekday, 1), 7)
            var cursor = scanStart
            while cursor <= todayStart {
                if cal.component(.weekday, from: cursor) == targetWeekday {
                    let key = periodKey(for: cursor, frequency: .weekly, calendar: cal)
                    if !alreadyGenerated.contains(key) {
                        let triggerDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: cursor) ?? cursor
                        occurrences.append(RecurringGenerationOccurrence(periodKey: key, date: triggerDate))
                    }
                }
                guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = next
            }

        case .monthly:
            let startComps = cal.dateComponents([.year, .month], from: scanStart)
            var monthCursor = cal.date(from: DateComponents(year: startComps.year, month: startComps.month, day: 1)) ?? scanStart
            let endComps = cal.dateComponents([.year, .month], from: todayStart)
            let endMonth = cal.date(from: DateComponents(year: endComps.year, month: endComps.month, day: 1)) ?? todayStart

            while monthCursor <= endMonth {
                let daysInMonth = cal.range(of: .day, in: .month, for: monthCursor)?.count ?? 28
                let clampedDay = min(max(rule.dayOfMonth, 1), daysInMonth)
                let mComps = cal.dateComponents([.year, .month], from: monthCursor)
                if let dueDay = cal.date(from: DateComponents(year: mComps.year, month: mComps.month, day: clampedDay, hour: 9, minute: 0, second: 0)) {
                    let dueDayStart = cal.startOfDay(for: dueDay)
                    if dueDayStart >= scanStart && dueDayStart <= todayStart {
                        let key = periodKey(for: dueDayStart, frequency: .monthly, calendar: cal)
                        if !alreadyGenerated.contains(key) {
                            occurrences.append(RecurringGenerationOccurrence(periodKey: key, date: dueDay))
                        }
                    }
                }
                guard let nextMonth = cal.date(byAdding: .month, value: 1, to: monthCursor) else { break }
                monthCursor = nextMonth
            }
        }

        return occurrences
    }

    static func nextTriggerDate(for rule: RecurringRule, after now: Date = Date(), calendar: Calendar? = nil) -> Date? {
        guard rule.enabled else { return nil }
        let cal = calendar ?? shanghaiCalendar()
        let todayStart = cal.startOfDay(for: now)
        let base = max(todayStart, cal.startOfDay(for: rule.startDate))

        switch rule.frequency {
        case .daily:
            let todayKey = periodKey(for: base, frequency: .daily, calendar: cal)
            if !rule.generatedPeriods.contains(todayKey) { return base }
            return cal.date(byAdding: .day, value: 1, to: base)

        case .weekly:
            let target = min(max(rule.weekday, 1), 7)
            for offset in 0..<14 {
                guard let d = cal.date(byAdding: .day, value: offset, to: base) else { continue }
                if cal.component(.weekday, from: d) == target {
                    let key = periodKey(for: d, frequency: .weekly, calendar: cal)
                    if !rule.generatedPeriods.contains(key) { return d }
                }
            }
            return nil

        case .monthly:
            let baseComps = cal.dateComponents([.year, .month], from: base)
            guard let firstOfMonth = cal.date(from: DateComponents(year: baseComps.year, month: baseComps.month, day: 1)) else { return nil }
            for mOffset in 0..<3 {
                guard let mDate = cal.date(byAdding: .month, value: mOffset, to: firstOfMonth) else { continue }
                let daysInMonth = cal.range(of: .day, in: .month, for: mDate)?.count ?? 28
                let clamped = min(max(rule.dayOfMonth, 1), daysInMonth)
                let mc = cal.dateComponents([.year, .month], from: mDate)
                if let candidate = cal.date(from: DateComponents(year: mc.year, month: mc.month, day: clamped)) {
                    let key = periodKey(for: candidate, frequency: .monthly, calendar: cal)
                    if candidate >= base && !rule.generatedPeriods.contains(key) {
                        return candidate
                    }
                }
            }
            return nil
        }
    }
}

final class RecurringStore: ObservableObject {
    static let shared = RecurringStore()

    @Published private var storedRules: [RecurringRule] = []
    var rules: [RecurringRule] {
        get { storedRules }
        set { do { try persistRules(newValue) } catch { lastSummaryMessage = "固定规则保存失败：\(error.localizedDescription)" } }
    }
    private let storageURL: URL
    private let writer: (Data, URL) throws -> Void
    private var loadBlocked = false
    @Published var lastCheckAt: Date?
    @Published var lastSummaryMessage: String = ""

    init(storageURL: URL? = nil, writer: @escaping (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }) {
        self.storageURL = storageURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("recurring_rules.json")
        self.writer = writer
        do { storedRules = try JSONDecoder().decode([RecurringRule].self, from: Data(contentsOf: self.storageURL)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {}
        catch { loadBlocked = true; lastSummaryMessage = "固定规则读取失败：\(error.localizedDescription)" }
    }

    private func persistRules(_ candidate: [RecurringRule]) throws {
        guard !loadBlocked else { throw LedgerStore.StorageError.blocked }
        try writer(JSONEncoder().encode(candidate), storageURL)
        storedRules = candidate
    }

    static func transactionID(ruleID: UUID, periodKey: String) -> UUID {
        let hash = Array(SHA256.hash(data: Data("recurring:\(ruleID.uuidString.lowercased()):\(periodKey)".utf8)))
        return UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5],
                           (hash[6] & 0x0f) | 0x50, hash[7], (hash[8] & 0x3f) | 0x80,
                           hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]))
    }

    func add(_ rule: RecurringRule) {
        var copy = rule
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.note = copy.note.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.category = CategorySystem.normalize(copy.category, type: copy.type)
        copy.updatedAt = Date()
        rules.insert(copy, at: 0)
    }

    func update(_ rule: RecurringRule) {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        var copy = rule
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.note = copy.note.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.category = CategorySystem.normalize(copy.category, type: copy.type)
        copy.updatedAt = Date()
        rules[idx] = copy
    }

    func toggleEnabled(id: UUID) {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[idx].enabled.toggle()
        rules[idx].updatedAt = Date()
    }

    func delete(id: UUID) {
        rules.removeAll { $0.id == id }
    }

    /// Runs idempotent due-check & missed-period catch-up. Returns number of generated transactions.
    @discardableResult
    @MainActor
    func runDueCheck(ledger: LedgerStore, now: Date = Date(), notify: Bool = true) -> Int {
        lastCheckAt = now
        var toAdd: [Tx] = []
        var summaryParts: [String] = []
        var updatedRules = rules
        var didMutateRules = false

        for idx in updatedRules.indices {
            let rule = updatedRules[idx]
            let due = RecurringEngine.dueOccurrences(for: rule, now: now)
            guard !due.isEmpty else { continue }

            var ruleGenCount = 0
            for occ in due {
                let mergedNote = [rule.note, "固定\(rule.scheduleDescription)"]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                let tx = Tx(
                    id: Self.transactionID(ruleID: rule.id, periodKey: occ.periodKey),
                    type: rule.type,
                    amountCents: rule.amountCents,
                    category: CategorySystem.normalize(rule.category, type: rule.type),
                    note: mergedNote,
                    merchant: rule.name,
                    platform: "",
                    date: occ.date,
                    source: "recurring"
                )
                toAdd.append(tx)
                updatedRules[idx].generatedPeriods.append(occ.periodKey)
                ruleGenCount += 1
            }
            // Keep period log bounded (latest 150 keys per rule is >4 months daily / >12 years monthly)
            if updatedRules[idx].generatedPeriods.count > 150 {
                updatedRules[idx].generatedPeriods = Array(updatedRules[idx].generatedPeriods.suffix(150))
            }
            updatedRules[idx].updatedAt = now
            didMutateRules = true

            if ruleGenCount == 1 {
                summaryParts.append("\(rule.name) \(yuan(rule.amountYuan))")
            } else {
                summaryParts.append("\(rule.name) \(yuan(rule.amountYuan))×\(ruleGenCount)")
            }
        }

        guard !toAdd.isEmpty else {
            lastSummaryMessage = "暂无到期或漏记的固定支出"
            return 0
        }

        let addedCount: Int
        do {
            addedCount = try ledger.addBatchDurably(toAdd)
            if didMutateRules { try persistRules(updatedRules) }
        } catch {
            lastSummaryMessage = "固定记录保存失败，保留周期供重试：\(error.localizedDescription)"
            return 0
        }
        let msg = "已自动生成 \(addedCount) 笔固定记录：\(summaryParts.joined(separator: "、"))"
        lastSummaryMessage = msg
        if notify && addedCount > 0 {
            Notifier.send(
                title: addedCount == 1 ? "已自动记账（固定支出）" : "已自动补记 \(addedCount) 笔固定支出",
                body: summaryParts.joined(separator: "、")
            )
        }
        ServerSync.sync(store: ledger)
        return addedCount
    }
}

// MARK: - Settings UI for Recurring Fixed Expenses

struct RecurringRulesView: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var recurringStore = RecurringStore.shared

    @State private var editingRule: RecurringRule?
    @State private var showAddSheet = false
    @State private var statusMessage = ""

    var body: some View {
        List {
            Section {
                if recurringStore.rules.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有固定支出规则")
                            .font(.subheadline.weight(.semibold))
                        Text("到期自动生成并同步，漏记自动补齐。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }

                ForEach(recurringStore.rules) { rule in
                    HStack(spacing: 10) {
                        CategoryIconBadge(category: rule.category, type: rule.type, size: 34)
                            .opacity(rule.enabled ? 1 : 0.45)

                        Button {
                            editingRule = rule
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(rule.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(rule.enabled ? Color.primary : Color.secondary)
                                    Text(rule.scheduleDescription)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.065), in: Capsule())
                                        .foregroundStyle(.secondary)
                                }
                                HStack(spacing: 6) {
                                    Text("\(rule.category) · \((rule.type == .expense ? "-" : "+"))\(yuan(rule.amountYuan))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let next = RecurringEngine.nextTriggerDate(for: rule) {
                                        Text("下次 \(next.formatted(.dateTime.month().day()))")
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                    } else if !rule.enabled {
                                        Text("已暂停")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        Toggle("", isOn: Binding(
                            get: { rule.enabled },
                            set: { _ in recurringStore.toggleEnabled(id: rule.id) }
                        ))
                        .labelsHidden()
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            recurringStore.delete(id: rule.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("规则列表（同一周期严格只生成一次）")
            }

            Section {
                Button {
                    let count = recurringStore.runDueCheck(ledger: ledgerStore, notify: true)
                    statusMessage = count > 0 ? recurringStore.lastSummaryMessage : "检查完成，暂无到期或漏记规则"
                } label: {
                    Label("立即检查并补生成漏记", systemImage: "arrow.clockwise")
                }

                if !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("规则存本机，生成账单标记 recurring 并同步服务器；多日未开 App 最多补齐近 90 天。")
            }
        }
        .navigationTitle("固定支出自动记录")
        .navigationBarTitleDisplayMode(.inline)
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAddSheet = true
                } label: {
                    Label("新增规则", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            RecurringRuleEditorSheet(existing: nil)
        }
        .sheet(item: $editingRule) { rule in
            RecurringRuleEditorSheet(existing: rule)
        }
    }
}

private struct RecurringRuleEditorSheet: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var recurringStore = RecurringStore.shared
    @Environment(\.dismiss) private var dismiss

    let existing: RecurringRule?

    @State private var name: String
    @State private var type: TxType
    @State private var amountText: String
    @State private var category: String
    @State private var frequency: RecurringFrequencyType
    @State private var weekday: Int
    @State private var dayOfMonth: Int
    @State private var enabled: Bool
    @State private var note: String
    @State private var startDate: Date
    private enum Field: Hashable { case name, amount, note }
    @FocusState private var focusedField: Field?

    private let weekdayOptions: [(Int, String)] = [
        (2, "周一"), (3, "周二"), (4, "周三"), (5, "周四"), (6, "周五"), (7, "周六"), (1, "周日")
    ]

    init(existing: RecurringRule?) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _type = State(initialValue: existing?.type ?? .expense)
        _amountText = State(initialValue: existing.map { String(format: "%.2f", $0.amountYuan) } ?? "")
        _category = State(initialValue: existing?.category ?? "居住")
        _frequency = State(initialValue: existing?.frequency ?? .monthly)
        _weekday = State(initialValue: existing?.weekday ?? 2)
        _dayOfMonth = State(initialValue: existing?.dayOfMonth ?? 1)
        _enabled = State(initialValue: existing?.enabled ?? true)
        _note = State(initialValue: existing?.note ?? "")
        _startDate = State(initialValue: existing?.startDate ?? Date())
    }

    private var validAmount: Double? {
        let cleaned = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "，", with: "")
            .replacingOccurrences(of: ",", with: "")
        guard let v = Double(cleaned), v.isFinite, v > 0 else { return nil }
        return v
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Picker("类型", selection: $type) {
                    ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                TextField("规则名称", text: $name)
                    .focused($focusedField, equals: .name)
                    .id(Field.name)

                HStack {
                    Text("¥").font(.title3)
                    TextField("金额", text: $amountText)
                        .keyboardType(.decimalPad)
                        .font(.title3.bold())
                        .focused($focusedField, equals: .amount)
                }
                .id(Field.amount)

                CompactCategoryPickerRow(selection: $category, type: type)

                Section("执行周期") {
                    Picker("频率", selection: $frequency) {
                        ForEach(RecurringFrequencyType.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    if frequency == .weekly {
                        Picker("每周几", selection: $weekday) {
                            ForEach(weekdayOptions, id: \.0) { val, label in
                                Text(label).tag(val)
                            }
                        }
                    } else if frequency == .monthly {
                        Stepper("每月 \(dayOfMonth) 号", value: $dayOfMonth, in: 1...31)
                        if dayOfMonth > 28 {
                            Text("遇到小月（如 2 月）会自动按该月最后一天生成。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    DatePicker("开始生效日期", selection: $startDate, displayedComponents: .date)
                    Toggle("启用此规则", isOn: $enabled)
                }

                TextField("商品（流水大字，可选）", text: $note)
                    .focused($focusedField, equals: .note)
                    .id(Field.note)
            }
            .background(KeyboardDismissOnTap())
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: focusedField) { _, field in
                guard let field else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(field, anchor: .center)
                    }
                }
            }
            }
            .navigationTitle(existing == nil ? "新增固定支出" : "编辑固定支出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let v = validAmount else { return }
                        let cents = Int((v * 100).rounded())
                        if var rule = existing {
                            rule.name = name
                            rule.type = type
                            rule.amountCents = cents
                            rule.category = category
                            rule.frequency = frequency
                            rule.weekday = weekday
                            rule.dayOfMonth = dayOfMonth
                            rule.enabled = enabled
                            rule.note = note
                            rule.startDate = startDate
                            recurringStore.update(rule)
                        } else {
                            let newRule = RecurringRule(
                                name: name,
                                amountCents: cents,
                                type: type,
                                category: category,
                                frequency: frequency,
                                weekday: weekday,
                                dayOfMonth: dayOfMonth,
                                enabled: enabled,
                                note: note,
                                startDate: startDate
                            )
                            recurringStore.add(newRule)
                        }
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || validAmount == nil)
                }
            }
            .onChange(of: type) { _, newType in
                let cats = ledgerStore.categories(for: newType)
                if !cats.contains(category), let first = cats.first {
                    category = first
                }
            }
        }
    }
}
