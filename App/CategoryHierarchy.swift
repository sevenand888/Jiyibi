import SwiftUI
import UIKit
import SFSymbolsPicker

struct CategoryAppearance: Codable, Equatable {
    let category: String
    let type: TxType
    var parent: String
    var symbol: String
}

/// Presentation metadata preserves the category keys used by old transactions and sync.
final class CategoryAppearanceStore: ObservableObject {
    static let shared = CategoryAppearanceStore()
    @Published private(set) var entries: [CategoryAppearance]
    private let defaults: UserDefaults
    private let key = "categoryAppearance.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([CategoryAppearance].self, from: $0) } ?? []
    }

    func entry(for category: String, type: TxType?) -> CategoryAppearance? {
        entries.first { $0.category == category && (type == nil || $0.type == type) }
    }

    @discardableResult
    func set(category: String, type: TxType, parent: String, symbol: String) -> Bool {
        guard !category.isEmpty, !symbol.isEmpty, parent != category,
              !parent.contains("·"), UIImage(systemName: symbol) != nil else { return false }
        entries.removeAll { $0.category == category && $0.type == type }
        entries.append(CategoryAppearance(category: category, type: type, parent: parent, symbol: symbol))
        persist()
        return true
    }

    func remove(category: String, type: TxType) {
        entries.removeAll { $0.category == category && $0.type == type }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }
}

struct CategoryFamily: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let categories: [String]
    var hasChildren: Bool { categories.count > 1 || categories.first != name }
}

enum CategoryHierarchy {
    static func parent(of category: String, type: TxType, appearances: [CategoryAppearance]) -> String {
        if let override = appearances.first(where: { $0.category == category && $0.type == type }) {
            return override.parent
        }
        if category.contains("·") { return String(category.split(separator: "·")[0]) }
        if type == .expense && ["日用", "居住", "通讯"].contains(category) { return "日常" }
        return ""
    }

    static func families(available: [String], type: TxType, appearances: [CategoryAppearance] = CategoryAppearanceStore.shared.entries) -> [CategoryFamily] {
        var order: [String] = []
        var grouped: [String: [String]] = [:]
        for category in available {
            let parent = parent(of: category, type: type, appearances: appearances)
            let root = parent.isEmpty ? category : parent
            if grouped[root] == nil { order.append(root) }
            if grouped[root]?.contains(category) != true { grouped[root, default: []].append(category) }
        }
        return order.map { name in
            let items = grouped[name] ?? []
            let catalog = CategorySystem.catalog(for: type).map(\.name)
            let children = items.filter { $0 != name }.enumerated().sorted { lhs, rhs in
                let left = catalog.firstIndex(of: lhs.element) ?? Int.max
                let right = catalog.firstIndex(of: rhs.element) ?? Int.max
                return left == right ? lhs.offset < rhs.offset : left < right
            }.map(\.element)
            return CategoryFamily(name: name, categories: (items.contains(name) ? [name] : []) + children)
        }
    }

    static func leaf(_ name: String) -> String { String(name.split(separator: "·").last ?? Substring(name)) }

    static func displayPath(_ category: String, type: TxType) -> String {
        guard let custom = CategoryAppearanceStore.shared.entry(for: category, type: type) else { return category }
        return custom.parent.isEmpty ? leaf(category) : "\(custom.parent)·\(leaf(category))"
    }

    static func root(for category: String, type: TxType) -> String {
        let p = parent(of: category, type: type, appearances: CategoryAppearanceStore.shared.entries)
        return p.isEmpty ? category : p
    }

    static func categoryName(leaf: String, parent: String) -> String? {
        let value = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 24, !value.contains("·"), !parent.contains("·"), value != parent else { return nil }
        return parent.isEmpty ? value : "\(parent)·\(value)"
    }
}

struct HierarchicalCategoryGrid: View {
    let categories: [String]
    let type: TxType
    @Binding var selection: String
    var columns = 4
    var familyLimit: Int? = nil
    @ObservedObject private var appearance = CategoryAppearanceStore.shared

    var body: some View {
        let all = CategoryHierarchy.families(available: categories, type: type, appearances: appearance.entries)
        let shown = familyLimit.map { Array(all.prefix($0)) } ?? all
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 10) {
            ForEach(shown) { family in
                CategoryFamilyButton(family: family, type: type, selection: $selection)
                    .id(family.name)
            }
        }
    }
}

private struct CategoryFamilyButton: View {
    let family: CategoryFamily
    let type: TxType
    @Binding var selection: String
    @State private var expanded = false

    private var selected: Bool { family.categories.contains(selection) }
    private var color: Color { CategorySystem.color(for: family.name, type: type) }

    var body: some View {
        Button {
            if family.hasChildren { expanded = true }
            else if let value = family.categories.first { selection = value }
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            VStack(spacing: 5) {
                CategoryIconBadge(category: family.name, type: type, size: 34)
                HStack(spacing: 2) {
                    Text(CategoryHierarchy.displayPath(family.name, type: type)).lineLimit(1).minimumScaleFactor(0.75)
                    if family.hasChildren { Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)) }
                }
                .font(.caption2.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? color : .primary)
                if selected && selection != family.name {
                    Text(CategoryHierarchy.leaf(selection)).font(.caption2).foregroundStyle(color).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 68)
            .padding(.vertical, 5)
            .appGlassSurface(cornerRadius: 12, tint: selected ? color : nil, borderTint: selected ? color : nil, borderWidth: selected ? 1.2 : 0.6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(family.hasChildren ? "\(family.name)，展开子分类" : family.name)
        .accessibilityValue(selected ? "已选\(selection)" : "")
        // Apple popover + compact adaptation keeps child choices anchored on iPhone.
        // https://developer.apple.com/documentation/swiftui/view/presentationcompactadaptation(_:)
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(family.name).font(.headline)
                    Spacer()
                    Button("关闭") { expanded = false }.font(.subheadline)
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
                        ForEach(family.categories, id: \.self) { category in
                            Button {
                                selection = category
                                expanded = false
                                UISelectionFeedbackGenerator().selectionChanged()
                            } label: {
                                VStack(spacing: 6) {
                                    CategoryIconBadge(category: category, type: type, size: 36)
                                    Text(category == family.name ? "不分子类" : CategoryHierarchy.leaf(category))
                                        .font(.caption).lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, minHeight: 66)
                                .padding(5)
                                .background(selection == category ? color.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("选择\(category)")
                            .accessibilityAddTraits(selection == category ? .isSelected : [])
                        }
                    }
                }
                .frame(height: min(360, CGFloat((family.categories.count + 2) / 3) * 88))
            }
            .padding(16)
            .frame(width: 300)
            .presentationCompactAdaptation(.popover)
        }
    }
}

struct CategoryEditorSheet: View {
    @EnvironmentObject private var ledger: LedgerStore
    @Environment(\.dismiss) private var dismiss
    let type: TxType
    let existing: String?
    var onSave: () -> Void = {}
    @State private var name = ""
    @State private var parent = ""
    @State private var symbol = "tag.fill"
    @State private var showIcons = false
    @State private var error: String?
    @ObservedObject private var appearance = CategoryAppearanceStore.shared

    private var parentOptions: [String] {
        CategoryHierarchy.families(available: ledger.categories(for: type), type: type)
            .map(\.name).filter { $0 != existing && !$0.contains("·") }
    }

    private var ownsChildren: Bool {
        guard let existing else { return false }
        return ledger.categories(for: type).contains {
            $0 != existing && CategoryHierarchy.parent(of: $0, type: type, appearances: appearance.entries) == existing
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let existing { LabeledContent("分类名称", value: CategoryHierarchy.leaf(existing)) }
                    else { TextField("分类名称", text: $name).accessibilityLabel("新分类名称") }
                    Picker("所属类别", selection: $parent) {
                        Text("无，作为一级分类").tag("")
                        ForEach(parentOptions, id: \.self) { Text($0).tag($0) }
                    }
                    .accessibilityLabel("分类所属类别")
                    .disabled(ownsChildren)
                    Button { showIcons = true } label: {
                        HStack {
                            Text("分类图标")
                            Spacer()
                            Image(systemName: symbol).font(.title2).frame(width: 32, height: 32)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("选择分类图标")
                } footer: {
                    Text(ownsChildren ? "该类别已有子分类，保留为一级类别。可以在各子分类里调整归属。" : "选择所属类别后，手动记账时点击该类别即可展开子分类。")
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .appGlassListCanvas()
            .navigationTitle(existing == nil ? "新增\(type.rawValue)分类" : "编辑分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存", action: save) }
            }
            .sheet(isPresented: $showIcons) {
                // MIT component; uses SFSafeSymbols to browse the available system catalog.
                // https://github.com/alessiorubicini/SFSymbolsPickerForSwiftUI/tree/1.1.0
                SymbolsPicker(selection: $symbol, title: Text("选择分类图标"), searchLabel: Text("搜索图标"), autoDismiss: true)
            }
            .onAppear {
                if let existing {
                    name = CategoryHierarchy.leaf(existing)
                    parent = CategoryHierarchy.parent(of: existing, type: type, appearances: appearance.entries)
                    symbol = CategorySystem.icon(for: existing, type: type)
                }
            }
        }
    }

    private func save() {
        let category: String
        if let existing { category = existing }
        else {
            guard let value = CategoryHierarchy.categoryName(leaf: name, parent: parent) else {
                error = "请输入 1–24 字的分类名称，不包含层级分隔符。"; return
            }
            guard !ledger.categories(for: type).contains(value) else { error = "该分类已存在。"; return }
            category = value
        }
        guard appearance.set(category: category, type: type, parent: parent, symbol: symbol) else {
            error = "该图标或所属类别不可用，请重新选择。"; return
        }
        if existing == nil { _ = ledger.addCategory(category, type: type) }
        dismissDiaryKeyboard()
        onSave()
        dismiss()
    }
}
