import Foundation
import SwiftUI
import UIKit

// MARK: - Quick Bookkeeping Templates (Req 7a)

struct BookkeepingTemplate: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var amountCents: Int
    var type: TxType = .expense
    var category: String
    var merchant: String = ""
    var note: String = ""
    var isManual: Bool = true       // true = pinned/starred by user; false = auto-suggested candidate
    var frequencyCount: Int = 0
    var createdAt: Date = Date()

    var amountYuan: Double { Double(amountCents) / 100.0 }
}

final class TemplatesStore: ObservableObject {
    static let shared = TemplatesStore()

    @Published private(set) var savedTemplates: [BookkeepingTemplate] = []
    @Published private(set) var persistenceError: String?
    private let fileURL: URL
    private let reader: (URL) throws -> Data
    private let writer: (Data, URL) throws -> Void
    private var loaded = false

    init(storageURL: URL? = nil,
         reader: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
         writer: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        fileURL = storageURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("templates.json")
        self.reader = reader
        self.writer = writer
        _ = reload()
    }

    @discardableResult
    func reload() -> Bool {
        do {
            savedTemplates = try JSONDecoder().decode([BookkeepingTemplate].self, from: reader(fileURL))
            loaded = true
            persistenceError = nil
            return true
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoSuchFileError {
                savedTemplates = []
                loaded = true
                persistenceError = nil
                return true
            }
            loaded = false
            persistenceError = "模板读取失败，请恢复原文件或解锁设备后重试"
            return false
        }
    }

    func dismissPersistenceError() { persistenceError = nil }

    private func ensureLoaded() -> Bool { loaded || reload() }

    private func commit(_ candidate: [BookkeepingTemplate]) -> Bool {
        do {
            let data = try JSONEncoder().encode(candidate)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writer(data, fileURL)
            savedTemplates = candidate
            persistenceError = nil
            return true
        } catch {
            persistenceError = "模板保存失败，请重试"
            return false
        }
    }

    @discardableResult
    func pin(_ template: BookkeepingTemplate) -> Bool {
        guard ensureLoaded() else { return false }
        var copy = template
        copy.isManual = true
        let key = Self.dedupeKey(copy)
        guard !savedTemplates.contains(where: { Self.dedupeKey($0) == key }) else { return true }
        return commit([copy] + savedTemplates)
    }

    @discardableResult
    func addManual(name: String, amountCents: Int, type: TxType, category: String, merchant: String, note: String) -> Bool {
        guard ensureLoaded() else { return false }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, amountCents > 0 else { return false }
        let t = BookkeepingTemplate(
            name: cleanName,
            amountCents: amountCents,
            type: type,
            category: CategorySystem.normalize(category, type: type),
            merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            isManual: true
        )
        return commit([t] + savedTemplates)
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        guard ensureLoaded() else { return false }
        return commit(savedTemplates.filter { $0.id != id })
    }

    /// Generates up to `limit` frequent candidates from the last 90 days of transactions,
    /// excluding anything already pinned.
    static func autoCandidates(from txs: [Tx], existing: [BookkeepingTemplate], now: Date = Date(), limit: Int = 5) -> [BookkeepingTemplate] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -90, to: now) ?? Date.distantPast
        let pinnedKeys = Set(existing.map { dedupeKey($0) })
        struct GroupKey: Hashable {
            let label: String
            let category: String
            let amountCents: Int
            let type: TxType
        }
        var counts: [GroupKey: (count: Int, sample: Tx)] = [:]
        for tx in txs where tx.date >= cutoff && tx.amountCents > 0 {
            let label = !tx.merchant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? tx.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
                : tx.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label.count <= 16 else { continue }
            let cat = CategorySystem.normalize(tx.category, type: tx.type)
            let k = GroupKey(label: label, category: cat, amountCents: tx.amountCents, type: tx.type)
            if let cur = counts[k] {
                counts[k] = (cur.count + 1, cur.sample)
            } else {
                counts[k] = (1, tx)
            }
        }
        return counts
            .filter { $0.value.count >= 2 }
            .sorted {
                if $0.value.count != $1.value.count { return $0.value.count > $1.value.count }
                return $0.value.sample.date > $1.value.sample.date
            }
            .compactMap { key, info -> BookkeepingTemplate? in
                let candidate = BookkeepingTemplate(
                    name: key.label,
                    amountCents: key.amountCents,
                    type: key.type,
                    category: key.category,
                    merchant: info.sample.merchant,
                    note: info.sample.note == info.sample.merchant ? "" : info.sample.note,
                    isManual: false,
                    frequencyCount: info.count
                )
                guard !pinnedKeys.contains(dedupeKey(candidate)) else { return nil }
                return candidate
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func dedupeKey(_ t: BookkeepingTemplate) -> String {
        "\(t.type.rawValue)|\(t.category)|\(t.amountCents)|\(t.name.lowercased())"
    }
}

// MARK: - Home Quick Templates Strip

struct QuickTemplatesStrip: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var templatesStore = TemplatesStore.shared
    let onQuickRecord: (BookkeepingTemplate) -> Void
    @State private var showManager = false

    var body: some View {
        let autoItems = TemplatesStore.autoCandidates(from: ledgerStore.txs, existing: templatesStore.savedTemplates, limit: 4)
        let combined = Array((templatesStore.savedTemplates + autoItems).prefix(8))

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("常用一键记", systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("管理") { showManager = true }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.borderless)
            }

            if combined.isEmpty {
                Button { showManager = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                        Text("添加常吃/常买模板（同金额记满 2 次也会自动推荐）")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(combined) { tpl in
                            let color = CategorySystem.color(for: tpl.category, type: tpl.type)
                            Button {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                onQuickRecord(tpl)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: CategorySystem.icon(for: tpl.category, type: tpl.type))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(color)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 3) {
                                            Text(tpl.name)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if tpl.isManual {
                                                Image(systemName: "star.fill")
                                                    .font(.system(size: 8))
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                        Text("\(tpl.type == .expense ? "" : "+")¥\(String(format: tpl.amountCents % 100 == 0 ? "%.0f" : "%.2f", tpl.amountYuan))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(color.opacity(0.24), lineWidth: 0.8)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if !tpl.isManual {
                                    Button {
                                        templatesStore.pin(tpl)
                                    } label: {
                                        Label("收藏为常用模板", systemImage: "star")
                                    }
                                } else {
                                    Button(role: .destructive) {
                                        templatesStore.remove(id: tpl.id)
                                    } label: {
                                        Label("移除模板", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .alert("模板保存失败", isPresented: Binding(get: { templatesStore.persistenceError != nil }, set: { if !$0 { templatesStore.dismissPersistenceError() } })) {
            Button("好") { }
        } message: { Text(templatesStore.persistenceError ?? "请重试") }
        .sheet(isPresented: $showManager) {
            NavigationStack {
                TemplateManagerView(showsCloseButton: true)
            }
        }
    }
}

// MARK: - Template Manager View (Settings & Home "管理")

struct TemplateManagerView: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var templatesStore = TemplatesStore.shared
    @Environment(\.dismiss) private var dismiss
    var showsCloseButton: Bool = false

    @State private var showAddSheet = false

    var body: some View {
        let candidates = TemplatesStore.autoCandidates(from: ledgerStore.txs, existing: templatesStore.savedTemplates, limit: 10)
        List {
            Section("已收藏模板（首页显示）") {
                if templatesStore.savedTemplates.isEmpty {
                    Text("还没有收藏模板，点右上角「新增」或从下方高频推荐收藏。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(templatesStore.savedTemplates) { tpl in
                    HStack(spacing: 10) {
                        CategoryIconBadge(category: tpl.category, type: tpl.type, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tpl.name).font(.subheadline.weight(.semibold))
                            Text("\(tpl.category)\(tpl.note.isEmpty ? "" : " · " + tpl.note)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text((tpl.type == .expense ? "-" : "+") + yuan(tpl.amountYuan))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(tpl.type == .income ? Color.green : Color.primary)
                    }
                    .swipeActions {
                        Button(role: .destructive) { templatesStore.remove(id: tpl.id) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            if !candidates.isEmpty {
                Section("历史高频推荐（近 90 天 ≥2 次）") {
                    ForEach(candidates) { tpl in
                        HStack(spacing: 10) {
                            CategoryIconBadge(category: tpl.category, type: tpl.type, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tpl.name).font(.subheadline.weight(.semibold))
                                Text("\(tpl.category) · 近 90 天 \(tpl.frequencyCount) 次")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(yuan(tpl.amountYuan))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button("收藏") {
                                templatesStore.pin(tpl)
                            }
                            .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
        .navigationTitle("常用记账模板")
        .navigationBarTitleDisplayMode(.inline)
        .appGlassListCanvas()
        .contentMargins(.bottom, showsCloseButton ? 0 : CenterPlusTabBarMetrics.scrollClearance, for: .scrollContent)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showAddSheet = true } label: {
                    Label("新增", systemImage: "plus")
                }
            }
        }
        .alert("模板存储错误", isPresented: Binding(get: { templatesStore.persistenceError != nil }, set: { if !$0 { templatesStore.dismissPersistenceError() } })) {
            Button("好") { }
        } message: { Text(templatesStore.persistenceError ?? "请重试") }
        .sheet(isPresented: $showAddSheet) {
            AddTemplateSheet()
        }
    }
}

private struct AddTemplateSheet: View {
    @EnvironmentObject var ledgerStore: LedgerStore
    @ObservedObject private var templatesStore = TemplatesStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var type: TxType = .expense
    @State private var name = ""
    @State private var amountText = ""
    @State private var category = "餐饮"
    @State private var merchant = ""
    @State private var note = ""
    private enum Field: Hashable { case name, amount, merchant, note }
    @FocusState private var focusedField: Field?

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
                TextField("模板名称", text: $name)
                    .focused($focusedField, equals: .name)
                    .id(Field.name)
                HStack {
                    Text("¥")
                    TextField("金额", text: $amountText)
                        .keyboardType(.decimalPad)
                        .focused($focusedField, equals: .amount)
                }
                .id(Field.amount)
                CompactCategoryPickerRow(selection: $category, type: type)
                TextField("商品（流水大字，可选）", text: $note)
                    .focused($focusedField, equals: .note)
                    .id(Field.note)
                TextField("商户/平台（小字，可选）", text: $merchant)
                    .focused($focusedField, equals: .merchant)
                    .id(Field.merchant)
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
            .alert("模板存储错误", isPresented: Binding(get: { templatesStore.persistenceError != nil }, set: { if !$0 { templatesStore.dismissPersistenceError() } })) {
                Button("好") { }
            } message: { Text(templatesStore.persistenceError ?? "请重试") }
            .navigationTitle("新增模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let v = validAmount else { return }
                        let saved = templatesStore.addManual(
                            name: name,
                            amountCents: Int((v * 100).rounded()),
                            type: type,
                            category: category,
                            merchant: merchant,
                            note: note
                        )
                        if saved { dismiss() }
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
