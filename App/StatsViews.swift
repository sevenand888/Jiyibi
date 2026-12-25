import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Stats (with cycle switcher)

struct StatsView: View {
    @EnvironmentObject var store: LedgerStore
    @State private var cycleOffset = 0
    @State private var selectedCategory: String?

    var body: some View {
        let range = store.cycleRange(offset: cycleOffset)
        let cycle = store.txsInCycle(offset: cycleOffset).filter { $0.type == .expense }
        let incomeTotal = store.sum(store.txsInCycle(offset: cycleOffset), type: .income)
        let total = cycle.reduce(0) { $0 + $1.amount }
        let grouped = Dictionary(grouping: cycle, by: \.category)
            .map { (cat: $0.key, sum: $0.value.reduce(0) { $0 + $1.amount }, count: $0.value.count) }
            .sorted { $0.sum > $1.sum }
        let categoryColors = Dictionary(uniqueKeysWithValues: grouped.map {
            ($0.cat, CategorySystem.color(for: $0.cat, type: .expense))
        })
        let selectedRow = grouped.first { $0.cat == selectedCategory } ?? grouped.first
        let cal = Calendar.current
        let days: Int = {
            if cycleOffset == 0 {
                return max(1, (cal.dateComponents([.day], from: range.start, to: cal.startOfDay(for: Date())).day ?? 0) + 1)
            }
            return max(1, (cal.dateComponents([.day], from: range.start, to: range.end).day ?? 29) + 1)
        }()
        let merchants = Dictionary(grouping: cycle.filter { !$0.merchant.isEmpty }, by: \.merchant)
            .map { (name: $0.key, sum: $0.value.reduce(0) { $0 + $1.amount }, count: $0.value.count) }
            .sorted { $0.sum > $1.sum }
        let cycles: [(label: String, sum: Double)] = (0..<6).reversed().compactMap { back in
            guard let start = cal.date(byAdding: .month, value: -back, to: range.start),
                  let end = cal.date(byAdding: .month, value: 1, to: start) else { return nil }
            let sum = store.txs.filter { $0.type == .expense && $0.date >= start && $0.date < end }
                .reduce(0) { $0 + $1.amount }
            let f = DateFormatter(); f.dateFormat = "M月"
            return (f.string(from: start), sum)
        }
        let maxCycle = max(1, cycles.map(\.sum).max() ?? 1)

        NavigationStack {
            List {
                Section {
                    HStack {
                        Button { cycleOffset -= 1 } label: {
                            Image(systemName: "chevron.left.circle.fill").font(.title3)
                        }
                        .buttonStyle(.borderless)
                        Spacer()
                        VStack(spacing: 2) {
                            Text("\(shortDate(range.start)) – \(shortDate(range.end))")
                                .font(.subheadline.weight(.semibold))
                            if cycleOffset != 0 {
                                Button("回本周期") { cycleOffset = 0 }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                            }
                        }
                        Spacer()
                        Button { if cycleOffset < 0 { cycleOffset += 1 } } label: {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.title3)
                                .foregroundStyle(cycleOffset < 0 ? Color.accentColor : Color.secondary.opacity(0.25))
                        }
                        .buttonStyle(.borderless)
                        .disabled(cycleOffset >= 0)
                    }
                }
                .appGlassRowBackground()

                Section("概览") {
                    LabeledContent("支出", value: yuan(total))
                    LabeledContent("收入", value: yuan(incomeTotal))
                    LabeledContent("笔数", value: "\(cycle.count)")
                    LabeledContent("日均（\(days)天）", value: yuan(total / Double(days)))
                    if let biggest = cycle.max(by: { $0.amount < $1.amount }) {
                        LabeledContent("最大一笔", value: "\(biggest.merchant.isEmpty ? biggest.category : biggest.merchant) \(yuan(biggest.amount))")
                    }
                }
                .appGlassRowBackground()

                Section("分类占比 \(yuan(total))") {
                    if grouped.isEmpty { Text("还没有支出").foregroundStyle(.secondary) }
                    if total > 0 {
                        Chart(grouped, id: \.cat) { row in
                            SectorMark(angle: .value("金额", row.sum),
                                       innerRadius: .ratio(0.55),
                                       outerRadius: .ratio(row.cat == selectedRow?.cat ? 1.0 : 0.92),
                                       angularInset: 1.5)
                                .foregroundStyle(by: .value("分类", row.cat))
                                .opacity(row.cat == selectedRow?.cat ? 1 : 0.35)
                                .cornerRadius(4)
                        }
                        .chartForegroundStyleScale(
                            domain: grouped.map(\.cat),
                            range: grouped.map { categoryColors[$0.cat] ?? .gray }
                        )
                        .chartLegend(.hidden)
                        .frame(height: 220)
                        .overlay {
                            if let selectedRow {
                                VStack(spacing: 2) {
                                    Text(selectedRow.cat)
                                        .font(.headline)
                                    Text(yuan(selectedRow.sum))
                                        .font(.subheadline.weight(.semibold))
                                    Text("\(String(format: "%.0f%%", selectedRow.sum / total * 100)) · \(selectedRow.count) 笔")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .allowsHitTesting(false)
                            }
                        }
                        .animation(.easeInOut(duration: 0.2), value: selectedRow?.cat)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                            ForEach(grouped, id: \.cat) { row in
                                let color = categoryColors[row.cat] ?? .gray
                                let selected = row.cat == selectedRow?.cat
                                Button {
                                    selectedCategory = row.cat
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: CategorySystem.icon(for: row.cat, type: .expense))
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(color)
                                            .frame(width: 16)
                                        Text(row.cat)
                                            .font(.caption.weight(selected ? .semibold : .regular))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                        Spacer(minLength: 0)
                                        Text(String(format: "%.0f%%", row.sum / total * 100))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 7)
                                    .background(color.opacity(selected ? 0.18 : 0.06),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(color.opacity(selected ? 0.9 : 0.25),
                                                    lineWidth: selected ? 1.5 : 1)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(row.cat)，\(yuan(row.sum))，\(String(format: "%.0f%%", row.sum / total * 100))")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    ForEach(grouped, id: \.cat) { row in
                        NavigationLink {
                            CategoryDetailView(category: row.cat, txs: cycle.filter { $0.category == row.cat })
                        } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                CategoryIconBadge(category: row.cat, type: .expense, size: 28)
                                Text(row.cat)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text("\(row.count) 笔").font(.caption).foregroundStyle(.secondary)
                                Text(yuan(row.sum))
                                Text(total > 0 ? String(format: "%.0f%%", row.sum / total * 100) : "")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 38, alignment: .trailing)
                            }
                            ProgressView(value: total > 0 ? row.sum / total : 0)
                                .tint(categoryColors[row.cat] ?? .gray)
                        }
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        }
                    }
                }
                .appGlassRowBackground()

                if !merchants.isEmpty {
                    Section("商户 Top 5") {
                        ForEach(Array(merchants.prefix(5)), id: \.name) { m in
                            HStack {
                                Text(m.name)
                                Spacer()
                                Text("\(m.count) 笔").foregroundStyle(.secondary)
                                Text(yuan(m.sum))
                            }
                        }
                    }
                    .appGlassRowBackground()
                }
                Section("近 6 个周期") {
                    ForEach(cycles, id: \.label) { c in
                        HStack {
                            Text(c.label).frame(width: 44, alignment: .leading)
                            ProgressView(value: c.sum / maxCycle)
                            Text(yuan(c.sum)).foregroundStyle(.secondary)
                        }
                    }
                }
                .appGlassRowBackground()

            }
            .navigationTitle("统计")
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .onChange(of: cycleOffset) { _, _ in selectedCategory = nil }
        }
    }
}

// MARK: - Category drilldown

struct CategoryDetailView: View {
    let category: String
    let txs: [Tx]
    @State private var editing: Tx?

    var body: some View {
        List {
            Section {
                LabeledContent("合计", value: yuan(txs.reduce(0) { $0 + $1.amount }))
                LabeledContent("笔数", value: "\(txs.count)")
            }
            Section {
                ForEach(txs.sorted { $0.date > $1.date }) { tx in
                    Button { editing = tx } label: { TxRow(tx: tx) }
                        .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle(category)
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .sheet(item: $editing) { tx in EditTxView(tx: tx) }
    }
}
