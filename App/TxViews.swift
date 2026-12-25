import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Manual add (Mumu-style one-screen: compact stable grid + unified amount/note/save dock)

struct AddView: View {
    @State private var persistenceFailure: String?
    @EnvironmentObject var store: LedgerStore
    @Environment(\.dismiss) var dismiss
    @State private var type: TxType = .expense
    @State private var amountText = ""
    @State private var category = ""
    @State private var note = ""
    @State private var merchant = ""
    @State private var date = Date()
    @State private var showDatePicker = false
    @State private var frozenCategories: [String] = []
    @State private var frozenType: TxType?
    @State private var frozenAvailable: [String] = []

    private enum AddField: Hashable { case amount, note, merchant }
    @FocusState private var focusedField: AddField?

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 5)

    private var validAmount: Double? {
        parsePositiveAmount(amountText)
    }

    private func orderedCategories(for t: TxType) -> [String] {
        let available = store.categories(for: t)
        if frozenType == t && frozenAvailable == available && !frozenCategories.isEmpty {
            return frozenCategories
        }
        return CategorySystem.stableOrderedCategories(available: available, type: t, txs: store.txs)
    }

    private func snapshotCategories(for t: TxType, force: Bool = false) {
        let available = store.categories(for: t)
        if force || frozenType != t || frozenAvailable != available || frozenCategories.isEmpty {
            let ordered = CategorySystem.stableOrderedCategories(available: available, type: t, txs: store.txs)
            frozenCategories = ordered
            frozenType = t
            frozenAvailable = available
            if !available.contains(category), let first = ordered.first {
                category = first
            }
        }
    }

    private func saveTx() {
        guard let v = validAmount else { return }
        let finalCat = category.isEmpty ? (frozenCategories.first ?? "其他") : category
        let added = store.add(Tx(
            type: type,
            amountCents: Int((v * 100).rounded()),
            category: finalCat,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
            platform: "",
            date: date,
            source: "manual"
        ))
        guard added else {
            persistenceFailure = store.persistenceError ?? "保存失败，请重试"
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        dismiss()
    }

    var body: some View {
        let cats = orderedCategories(for: type)
        let activeCategory = category.isEmpty ? (cats.first ?? "其他") : category

        NavigationStack {
            VStack(spacing: 0) {
                // Compact category grid in stable frequency order — tapping NEVER reorders items
                ScrollViewReader { proxy in
                    ScrollView {
                        HierarchicalCategoryGrid(categories: cats, type: type, selection: $category, columns: 5)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: focusedField) { _, field in
                        if field != nil {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(CategoryHierarchy.root(for: activeCategory, type: type), anchor: .center)
                                }
                            }
                        }
                    }
                }
                .background { AppGlassTheme.canvasBackground }

                // Unified Amount + Note + Save floating clear Liquid Glass dock (no nested glass)
                AppGlassGroup(spacing: 10) {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                CategoryIconBadge(category: activeCategory, type: type, size: 22)
                                Text(CategoryHierarchy.displayPath(activeCategory, type: type))
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .padding(.leading, 6)
                            .padding(.trailing, 12)
                            .padding(.vertical, 5)
                            .appGlassControl(in: Capsule(), interactive: false)

                            Spacer()

                            Button {
                                showDatePicker.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "calendar")
                                        .font(.caption2)
                                    Text(shortDateTime(date))
                                        .font(.caption.weight(.medium))
                                        .monospacedDigit()
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .appGlassControl(in: Capsule(), interactive: true)
                            .accessibilityLabel("选择账单日期和时间")
                        }

                        // Sibling clear-glass input card + interactive Save capsule (zero nested glass)
                        HStack(alignment: .center, spacing: 8) {
                            VStack(spacing: 0) {
                                HStack(spacing: 8) {
                                    Text("¥")
                                        .font(.title2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    TextField("0.00", text: $amountText)
                                        .keyboardType(.decimalPad)
                                        .font(.system(size: 28, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .focused($focusedField, equals: .amount)
                                        .frame(maxWidth: .infinity)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)

                                Divider()
                                    .padding(.horizontal, 12)

                                HStack(spacing: 8) {
                                    Image(systemName: "square.and.pencil")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    TextField("商品（如盒饭、猫粮）", text: $note)
                                        .font(.subheadline)
                                        .focused($focusedField, equals: .note)
                                        .submitLabel(.done)
                                        .onSubmit {
                                            if validAmount != nil {
                                                saveTx()
                                            } else {
                                                focusedField = .amount
                                            }
                                        }
                                    if !note.isEmpty {
                                        Button {
                                            note = ""
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.footnote)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)

                                Divider()
                                    .padding(.horizontal, 12)

                                HStack(spacing: 8) {
                                    Image(systemName: "storefront")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    TextField("商户/平台（可选，如金饭碗、拼多多）", text: $merchant)
                                        .font(.subheadline)
                                        .focused($focusedField, equals: .merchant)
                                        .submitLabel(.done)
                                        .onSubmit {
                                            if validAmount != nil { saveTx() } else { focusedField = .amount }
                                        }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                            }
                            .appGlassControl(
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous),
                                interactive: true
                            )

                            Button {
                                saveTx()
                            } label: {
                                Text("保存")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(validAmount != nil ? Color.white : Color.secondary)
                                    .frame(width: 66)
                                    .frame(maxHeight: .infinity)
                                    .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .appGlassControl(
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous),
                                tint: validAmount != nil ? AppGlassTheme.centerButtonTint : nil,
                                tintOpacity: validAmount != nil ? 0.80 : nil,
                                interactive: validAmount != nil,
                                withShadow: validAmount != nil,
                                shadowRadius: 8,
                                shadowY: 3
                            )
                            .disabled(validAmount == nil)
                            .accessibilityLabel("保存这笔记录")
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 10)
            }
            .background {
                AppGlassTheme.canvasBackground
            }
            .background(KeyboardDismissOnTap())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Picker("类型", selection: $type) {
                        ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 148)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveTx() }
                        .fontWeight(.semibold)
                        .disabled(validAmount == nil)
                }
            }
            .ledgerPersistenceAlert($persistenceFailure)
            .sheet(isPresented: $showDatePicker) {
                BillDatePickerSheet(date: $date, title: "选择账单时间")
            }
            .onAppear {
                snapshotCategories(for: type, force: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    focusedField = .amount
                }
            }
            .onChange(of: type) { _, t in
                snapshotCategories(for: t, force: true)
            }
        }
    }
}

// MARK: - Confirm parsed screenshot

struct ConfirmBillView: View {
    @State private var persistenceFailure: String?
    @EnvironmentObject var store: LedgerStore
    @Environment(\.dismiss) var dismiss
    @State var bill: ParsedBill
    let source: String
    let title: String
    let aiWarning: String?
    let asrFallbackNotice: String?
    private let initialCategory: String
    @State private var amountText: String
    @State private var noteText: String
    private enum Field: Hashable { case amount, merchant, note }
    @FocusState private var focusedField: Field?

    init(
        bill: ParsedBill,
        source: String = "screenshot",
        title: String = "确认记账",
        aiWarning: String? = nil,
        asrFallbackNotice: String? = nil
    ) {
        _bill = State(initialValue: bill)
        self.source = source
        self.title = title
        self.aiWarning = aiWarning
        self.asrFallbackNotice = asrFallbackNotice
        self.initialCategory = bill.category
        _amountText = State(initialValue: bill.amountCents.map { String(format: "%.2f", Double($0) / 100) } ?? "")
        _noteText = State(initialValue: bill.product)
    }

    var body: some View {
        let validAmount = parsePositiveAmount(amountText)
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                if let asrFallbackNotice, !asrFallbackNotice.isEmpty {
                    Label(asrFallbackNotice, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                if let aiWarning, !aiWarning.isEmpty {
                    Label("\(aiWarning)（已回退本地规则，请核对）", systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if bill.amountCents == nil {
                    Label("没识别出金额，手动填一下", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                HStack {
                    Text("¥")
                    TextField("金额", text: $amountText)
                        .keyboardType(.decimalPad)
                        .font(.title2.bold())
                        .focused($focusedField, equals: .amount)
                }
                .id(Field.amount)
                Picker("类型", selection: $bill.type) {
                    ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                TextField("商品（流水大字，如盒饭、猫粮）", text: $noteText)
                    .focused($focusedField, equals: .note)
                    .id(Field.note)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
                TextField("商户/平台（小字，如金饭碗、拼多多）", text: $bill.merchant)
                    .focused($focusedField, equals: .merchant)
                    .id(Field.merchant)
                CompactCategoryPickerRow(selection: $bill.category, type: bill.type)
                if !bill.platform.isEmpty { LabeledContent("平台", value: bill.platform) }
                DatePicker("时间", selection: $bill.date, displayedComponents: [.date, .hourAndMinute])
                if !store.lastOCRText.isEmpty {
                    Section("识别文本") {
                        Text(store.lastOCRText).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .appGlassListCanvas()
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
            .navigationTitle(title)
            .ledgerPersistenceAlert($persistenceFailure)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil; dismissKeyboard() }
                }
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("入账") {
                        guard let v = validAmount else { return }
                        let tx = Tx(type: bill.type, amountCents: Int((v * 100).rounded()),
                                    category: bill.category, note: noteText, merchant: bill.merchant,
                                    platform: bill.platform, date: bill.date, source: source)
                        let result = store.addWithResult(tx)
                        guard result == .added else {
                            switch result {
                            case .duplicateSameId, .duplicateContent:
                                persistenceFailure = "这笔记录已存在，请核对流水"
                            case .persistenceFailed:
                                persistenceFailure = store.persistenceError ?? "保存失败，请重试"
                            case .added: break
                            }
                            return
                        }
                        if bill.productNeedsReview {
                            PendingReviewStore.shared.enqueueProductPending(tx: tx)
                        }
                        if bill.category != initialCategory {
                            CategoryRuleStore.shared.confirmRule(
                                merchant: bill.merchant,
                                content: noteText,
                                type: bill.type,
                                category: bill.category
                            )
                        } else if bill.needsPendingReview && !bill.matchedUserRule {
                            PendingReviewStore.shared.enqueueClassification(
                                tx: tx,
                                suggestedCategory: bill.category,
                                reason: bill.pendingReason.isEmpty ? "新商户，请确认分类" : bill.pendingReason,
                                blocksRuleLearning: bill.blocksRuleLearning
                            )
                        }
                        dismiss()
                    }
                    .disabled(validAmount == nil)
                }
            }
            .onChange(of: bill.type) { _, t in
                let list = store.categories(for: t)
                if !list.contains(bill.category), let first = list.first {
                    bill.category = first
                }
            }
        }
    }
}

// MARK: - List (search + filter + grouped by day)

struct TxListView: View {
    @State private var persistenceFailure: String?
    @EnvironmentObject var store: LedgerStore
    @State private var editing: Tx?
    @State private var searchText = ""
    @State private var typeFilter: TypeFilter = .all

    private enum TypeFilter: String, CaseIterable {
        case all = "全部"
        case expense = "支出"
        case income = "收入"
    }

    private struct DayGroup: Identifiable {
        let id: Date
        let title: String
        let expense: Double
        let income: Double
        let items: [Tx]
    }

    private var filteredTxs: [Tx] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.txs.filter { tx in
            switch typeFilter {
            case .all: break
            case .expense: if tx.type != .expense { return false }
            case .income: if tx.type != .income { return false }
            }
            guard !q.isEmpty else { return true }
            return tx.merchant.localizedCaseInsensitiveContains(q)
                || tx.category.localizedCaseInsensitiveContains(q)
                || tx.note.localizedCaseInsensitiveContains(q)
                || tx.platform.localizedCaseInsensitiveContains(q)
                || String(format: "%.2f", tx.amount).contains(q)
        }
    }

    private var groups: [DayGroup] {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M月d日 EEE"
        return Dictionary(grouping: filteredTxs) { cal.startOfDay(for: $0.date) }
            .map { day, items in
                let label: String
                if cal.isDateInToday(day) { label = "今天" }
                else if cal.isDateInYesterday(day) { label = "昨天" }
                else { label = fmt.string(from: day) }
                let exp = store.sum(items, type: .expense)
                let inc = store.sum(items, type: .income)
                return DayGroup(id: day, title: label, expense: exp, income: inc, items: items.sorted { $0.date > $1.date })
            }
            .sorted { $0.id > $1.id }
    }

    var body: some View {
        let filtered = filteredTxs
        let dayGroups = groups
        let totalExp = store.sum(filtered, type: .expense)
        let totalInc = store.sum(filtered, type: .income)

        NavigationStack {
            List {
                if !store.txs.isEmpty {
                    Section {
                        Picker("筛选", selection: $typeFilter) {
                            ForEach(TypeFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        HStack {
                            Text("共 \(filtered.count) 笔")
                                .foregroundStyle(.secondary)
                            Spacer()
                            if totalExp > 0 || typeFilter == .expense {
                                Text("支 \(yuan(totalExp))")
                            }
                            if totalInc > 0 || typeFilter == .income {
                                Text("收 \(yuan(totalInc))")
                                    .foregroundStyle(.green)
                            }
                        }
                        .font(.footnote)
                    }
                }

                ForEach(dayGroups) { group in
                    Section {
                        ForEach(group.items) { tx in
                            TxRow(tx: tx)
                                .contentShape(Rectangle())
                                .onTapGesture { editing = tx }
                                .swipeActions {
                                    Button(role: .destructive) {
                                        if !store.delete(tx) {
                                            persistenceFailure = store.persistenceError ?? "删除失败，请重试"
                                        }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            if group.expense > 0 {
                                Text("支 \(yuan(group.expense))")
                            }
                            if group.income > 0 {
                                Text("收 \(yuan(group.income))").foregroundStyle(.green)
                            }
                        }
                        .font(.caption)
                    }
                }
            }
            .navigationTitle("流水")
            .ledgerPersistenceAlert($persistenceFailure)
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .scrollDismissesKeyboard(.interactively)
            .searchable(text: $searchText, prompt: "搜商户、分类、备注、金额")
            .overlay {
                if store.txs.isEmpty {
                    ContentUnavailableView("还没有记录", systemImage: "tray")
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .sheet(item: $editing) { tx in EditTxView(tx: tx) }
        }
    }
}

// MARK: - Edit record

struct EditTxView: View {
    @State private var persistenceFailure: String?
    @EnvironmentObject var store: LedgerStore
    @Environment(\.dismiss) var dismiss
    let tx: Tx
    @State private var type: TxType
    @State private var amountText: String
    @State private var category: String
    @State private var note: String
    @State private var merchant: String
    @State private var date: Date
    @State private var confirmDelete = false
    private enum Field: Hashable { case amount, merchant, note }
    @FocusState private var focusedField: Field?

    init(tx: Tx) {
        self.tx = tx
        _type = State(initialValue: tx.type)
        _amountText = State(initialValue: String(format: "%.2f", tx.amount))
        _category = State(initialValue: tx.category)
        _note = State(initialValue: tx.note)
        _merchant = State(initialValue: tx.merchant)
        _date = State(initialValue: tx.date)
    }

    var body: some View {
        let validAmount = parsePositiveAmount(amountText)
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Picker("类型", selection: $type) {
                    ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("¥").font(.title2)
                    TextField("金额", text: $amountText)
                        .keyboardType(.decimalPad)
                        .font(.system(size: 28, weight: .bold))
                        .focused($focusedField, equals: .amount)
                }
                .id(Field.amount)
                CompactCategoryPickerRow(selection: $category, type: type)
                TextField("商品（流水大字，如盒饭、猫粮）", text: $note)
                    .focused($focusedField, equals: .note)
                    .id(Field.note)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
                TextField("商户/平台（小字，如金饭碗、拼多多）", text: $merchant)
                    .focused($focusedField, equals: .merchant)
                    .id(Field.merchant)
                DatePicker("时间", selection: $date, displayedComponents: [.date, .hourAndMinute])

                Section {
                    LabeledContent("来源", value: tx.source)
                    LabeledContent("同步状态", value: tx.synced == true ? "已同步到服务器" : "待同步")
                }

                Section {
                    Button("删除这条记录", role: .destructive) { confirmDelete = true }
                }
            }
            .appGlassListCanvas()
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
            .navigationTitle("编辑记录")
            .ledgerPersistenceAlert($persistenceFailure)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let val = validAmount else { return }
                        let saved = store.update(
                            id: tx.id,
                            type: type,
                            amountCents: Int((val * 100).rounded()),
                            category: category,
                            note: note,
                            merchant: merchant,
                            date: date
                        )
                        guard saved else {
                            persistenceFailure = store.txs.contains(where: { $0.id == tx.id })
                                ? (store.persistenceError ?? "保存失败，请重试")
                                : "这条记录已不存在，编辑内容已保留，请核对流水"
                            return
                        }
                        // 商户待填写流程：补写保存后立刻同步，服务器那笔不再留空商户
                        ServerSync.sync(store: store)
                        dismiss()
                    }
                    .disabled(validAmount == nil)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focusedField = nil; dismissKeyboard() }
                }
            }
            .onChange(of: type) { _, t in
                let list = store.categories(for: t)
                if !list.contains(category), let first = list.first {
                    category = first
                }
            }
            .confirmationDialog("删除这条记录？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard store.delete(tx) else {
                        persistenceFailure = store.persistenceError ?? "删除失败，请重试"
                        return
                    }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

// MARK: - Shared Bill Date/Time Picker Sheet

struct BillDatePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var date: Date
    var title: String = "选择账单时间"

    private func applyDayOffset(_ days: Int) {
        let cal = Calendar.current
        let timeComps = cal.dateComponents([.hour, .minute, .second], from: date)
        guard let targetDay = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: Date())),
              let updated = cal.date(
                bySettingHour: timeComps.hour ?? 12,
                minute: timeComps.minute ?? 0,
                second: timeComps.second ?? 0,
                of: targetDay
              ) else { return }
        date = updated
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Button("今天") { applyDayOffset(0) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("昨天") { applyDayOffset(-1) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("前天") { applyDayOffset(-2) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Spacer()
                        Text(shortDateTime(date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)

                    DatePicker("日期时间", selection: $date, displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.graphical)
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                        .padding(.horizontal)
                }
                .padding(.vertical, 12)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.fraction(0.70), .large])
    }
}

private extension View {
    func ledgerPersistenceAlert(_ message: Binding<String?>) -> some View {
        alert("操作未完成", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("好", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
