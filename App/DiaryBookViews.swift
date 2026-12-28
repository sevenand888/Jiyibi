import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Segment 2: Diary Book (Calendar heat grid + One-page-per-day timeline)

struct DiaryBookView: View {
    @EnvironmentObject var diaryStore: DiaryStore

    @State private var displayedMonthOffset = 0
    @State private var selectedDayKey: String?
    @State private var editingEntry: DiaryEntry?
    @State private var backdateRequest: DiaryBackdateRequest?
    @State private var entryToDelete: DiaryEntry?
    @State private var editingDigestRequest: DiaryDigestEditRequest?
    @State private var photoViewerRequest: DiaryPhotoViewerRequest?

    private var monthComponents: (year: Int, month: Int, firstDay: Date, daysInMonth: Int, leadingBlanks: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        let now = Date()
        let current = cal.dateComponents([.year, .month], from: now)
        let baseFirst = cal.date(from: DateComponents(year: current.year, month: current.month, day: 1, hour: 12)) ?? now
        let monthFirst = cal.date(byAdding: .month, value: displayedMonthOffset, to: baseFirst) ?? baseFirst
        let comps = cal.dateComponents([.year, .month], from: monthFirst)
        let days = cal.range(of: .day, in: .month, for: monthFirst)?.count ?? 30
        let weekday = cal.component(.weekday, from: monthFirst) // 1=Sun .. 7=Sat
        return (comps.year ?? 2026, comps.month ?? 12, monthFirst, days, weekday - 1)
    }

    private var countsByDay: [String: Int] {
        var counts = Dictionary(grouping: diaryStore.entries.filter { !$0.isDeleted }, by: \.dayKey)
            .mapValues(\.count)
        for (day, digest) in diaryStore.digestsByDay {
            if !digest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && counts[day] == nil {
                counts[day] = 1
            }
        }
        for (day, cards) in diaryStore.workCardsByDay where !cards.isEmpty && counts[day] == nil {
            counts[day] = 1
        }
        return counts
    }

    private var displayedDays: [(dayKey: String, items: [DiaryEntry], digest: DiaryDailyDigest?)] {
        let info = monthComponents
        let prefix = String(format: "%04d-%02d-", info.year, info.month)
        var dayKeys = Set<String>()
        for entry in diaryStore.entries where !entry.isDeleted {
            if let selectedDayKey {
                if entry.dayKey == selectedDayKey { dayKeys.insert(entry.dayKey) }
            } else if entry.dayKey.hasPrefix(prefix) {
                dayKeys.insert(entry.dayKey)
            }
        }
        for (day, digest) in diaryStore.digestsByDay {
            guard !digest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if let selectedDayKey {
                if day == selectedDayKey { dayKeys.insert(day) }
            } else if day.hasPrefix(prefix) {
                dayKeys.insert(day)
            }
        }
        for (day, cards) in diaryStore.workCardsByDay where !cards.isEmpty {
            if let selectedDayKey {
                if day == selectedDayKey { dayKeys.insert(day) }
            } else if day.hasPrefix(prefix) {
                dayKeys.insert(day)
            }
        }
        return dayKeys.sorted(by: >).map { day in
            (dayKey: day, items: diaryStore.fragments(for: day), digest: diaryStore.digest(for: day))
        }
    }

    var body: some View {
        let info = monthComponents
        let counts = countsByDay
        let dayGroups = displayedDays
        let todayKey = diaryStore.todayDayKey
        let memories = diaryStore.onThisDayMemories

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                // Req 7b: "那年今日" banner — ONLY shown when past-year entries exist for today's MM-DD
                if !memories.isEmpty {
                    DiaryOnThisDayCard(memories: memories, onJumpToDay: { targetKey in
                        jumpToDay(targetKey)
                    })
                }

                // Calendar card
                VStack(spacing: 12) {
                    HStack {
                        Button {
                            displayedMonthOffset -= 1
                            selectedDayKey = nil
                        } label: {
                            Image(systemName: "chevron.left.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上个月")

                        Spacer()
                        Text(DiaryCalendar.monthTitle(year: info.year, month: info.month))
                            .font(.headline)
                        Spacer()

                        Button {
                            if displayedMonthOffset < 0 {
                                displayedMonthOffset += 1
                                selectedDayKey = nil
                            }
                        } label: {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.title3)
                                .foregroundStyle(displayedMonthOffset < 0 ? Color.secondary : Color.secondary.opacity(0.25))
                        }
                        .buttonStyle(.plain)
                        .disabled(displayedMonthOffset >= 0)
                        .accessibilityLabel("下个月")
                    }

                    let weekdays = ["日", "一", "二", "三", "四", "五", "六"]
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 6) {
                        ForEach(weekdays, id: \.self) { w in
                            Text(w)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(0..<info.leadingBlanks, id: \.self) { _ in
                            Color.clear.frame(height: 36)
                        }
                        ForEach(1...info.daysInMonth, id: \.self) { day in
                            let key = String(format: "%04d-%02d-%02d", info.year, info.month, day)
                            let count = counts[key] ?? 0
                            let isSelected = selectedDayKey == key
                            let isToday = todayKey == key
                            Button {
                                selectedDayKey = isSelected ? nil : key
                            } label: {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(heatColor(count: count, isSelected: isSelected))
                                    if isToday && !isSelected {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color.accentColor, lineWidth: 1.5)
                                    }
                                    VStack(spacing: 1) {
                                        Text("\(day)")
                                            .font(.subheadline.monospacedDigit().weight(isSelected || isToday ? .bold : .regular))
                                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                                        if count > 0 {
                                            Circle()
                                                .fill(isSelected ? Color.white : Color.accentColor)
                                                .frame(width: 4, height: 4)
                                        }
                                    }
                                }
                                .frame(height: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(info.month)月\(day)日，\(count) 条日记")
                        }
                    }

                    if let selectedDayKey {
                        HStack(spacing: 10) {
                            Text("已筛选 \(selectedDayKey)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                backdateRequest = DiaryBackdateRequest(dayKey: selectedDayKey)
                            } label: {
                                Label("补记这一天", systemImage: "plus.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            Button("显示本月全部") { self.selectedDayKey = nil }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderless)
                        }
                    }
                }
                .appGlassCard(cornerRadius: 20, padding: 14)

                // Digest sync conflicts (if any)
                ForEach(diaryStore.pendingDigestConflicts) { conflict in
                    DiaryDigestConflictBanner(conflict: conflict)
                }

                // Day list (one page per day: upper 原稿 fragments, lower AI 整理)
                if dayGroups.isEmpty {
                    VStack(spacing: 12) {
                        ContentUnavailableView(
                            selectedDayKey == nil ? "这个月还没有日记" : "这一天没有日记",
                            systemImage: "book.closed",
                            description: Text(
                                selectedDayKey == nil
                                    ? "切到「记录」用语音或文字记下今天，或在日历上点选某天补记"
                                    : "可以直接补记 \(selectedDayKey ?? "") 的日记或照片"
                            )
                        )
                        Button {
                            let targetDay = selectedDayKey ?? todayKey
                            backdateRequest = DiaryBackdateRequest(dayKey: targetDay)
                        } label: {
                            Label(
                                selectedDayKey == nil ? "补记日记" : "补记这一天",
                                systemImage: "square.and.pencil"
                            )
                            .font(.subheadline.weight(.semibold))
                        }
                        .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                    }
                    .padding(.vertical, 20)
                } else {
                    ForEach(dayGroups, id: \.dayKey) { group in
                        DiaryDayPageView(
                            dayKey: group.dayKey,
                            todayKey: todayKey,
                            fragments: group.items,
                            digest: group.digest,
                            onEditFragment: { editingEntry = $0 },
                            onDeleteFragment: { entryToDelete = $0 },
                            onTapPhoto: { photos, idx in
                                photoViewerRequest = DiaryPhotoViewerRequest(photos: photos, initialIndex: idx)
                            },
                            onEditDigest: { targetDay in
                                editingDigestRequest = DiaryDigestEditRequest(
                                    id: targetDay,
                                    dayKey: targetDay,
                                    initialText: diaryStore.digest(for: targetDay)?.text ?? "",
                                    fragmentsCount: group.items.count
                                )
                            },
                            onAddFragment: { targetDay in
                                backdateRequest = DiaryBackdateRequest(dayKey: targetDay)
                            }
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .floatingTabBarScrollClearance()
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $editingEntry) { entry in
            DiaryEntryEditSheet(entry: entry)
        }
        .sheet(item: $backdateRequest) { req in
            DiaryBackdateCreateSheet(initialDayKey: req.dayKey)
        }
        .sheet(item: $editingDigestRequest) { req in
            DiaryDigestEditSheet(request: req)
        }
        .fullScreenCover(item: $photoViewerRequest) { req in
            DiaryPhotoViewerSheet(request: req)
        }
        .confirmationDialog(
            "删除这条日记？",
            isPresented: Binding(get: { entryToDelete != nil }, set: { if !$0 { entryToDelete = nil } }),
            titleVisibility: .visible
        ) {
            let hasPhotos = !(entryToDelete?.photos.isEmpty ?? true)
            Button(hasPhotos ? "删除日记与本地照片（保留账单/OSS）" : "删除日记（保留关联账单）", role: .destructive) {
                if let target = entryToDelete {
                    diaryStore.deleteEntry(target)
                }
                entryToDelete = nil
            }
            Button("取消", role: .cancel) { entryToDelete = nil }
        }
    }

    private func jumpToDay(_ dayKey: String) {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]) else { return }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        let nowComps = cal.dateComponents([.year, .month], from: Date())
        let curY = nowComps.year ?? y
        let curM = nowComps.month ?? m
        displayedMonthOffset = (y - curY) * 12 + (m - curM)
        selectedDayKey = dayKey
    }

    private func heatColor(count: Int, isSelected: Bool) -> Color {
        if isSelected { return AppGlassTheme.centerButtonTint }
        switch count {
        case 0: return Color.clear
        case 1: return Color.accentColor.opacity(0.14)
        case 2: return Color.accentColor.opacity(0.28)
        default: return Color.accentColor.opacity(0.45)
        }
    }
}

// MARK: - Segment 3: Weekly Analysis Reports

struct DiaryAnalysisView: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @State private var selectedReport: DiaryAnalysisReport?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                    Text("每周日 03:00 自动生成（含消费复盘），08:30 本地提醒")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4)

                if diaryStore.reports.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("还没有周分析报告")
                            .font(.headline)
                        Text("同步日记后，服务器会在每周日凌晨分析最近 7 个完整日。报告生成后这里会出现未读红点，打开 App 即可拉取。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                        if diaryStore.hasConfiguredToken {
                            Button {
                                Task { await diaryStore.syncNow(silent: false) }
                            } label: {
                                if diaryStore.isSyncing {
                                    ProgressView().scaleEffect(0.85)
                                } else {
                                    Label("拉取最新报告", systemImage: "arrow.clockwise")
                                }
                            }
                            .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                            .disabled(diaryStore.isSyncing)
                        } else {
                            Button("去设置填写日记令牌") {
                                diaryStore.selectedMainTab = 3
                            }
                            .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .padding(.horizontal, 20)
                    .appGlassCard(cornerRadius: 20, padding: 0)
                } else {
                    ForEach(diaryStore.reports) { report in
                        Button {
                            selectedReport = report
                            diaryStore.markReportRead(report)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    if report.isUnread {
                                        Circle()
                                            .fill(Color.red)
                                            .frame(width: 8, height: 8)
                                    }
                                    Text("\(report.periodStart) – \(report.periodEnd)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if report.isUnread {
                                        Text("新")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.red.opacity(0.14), in: Capsule())
                                            .foregroundStyle(.red)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                Text(report.title)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(report.bodyMarkdown.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespacesAndNewlines))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .appGlassCard(cornerRadius: 18, padding: 14)
                            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .floatingTabBarScrollClearance()
        .refreshable {
            await diaryStore.syncNow(silent: false)
        }
        .sheet(item: $selectedReport) { report in
            DiaryReportDetailView(report: report)
        }
    }
}

struct DiaryReportDetailView: View {
    @Environment(\.dismiss) var dismiss
    let report: DiaryAnalysisReport

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(report.periodStart) – \(report.periodEnd)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    DiaryMarkdownView(markdown: report.bodyMarkdown)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background { AppGlassTheme.canvasBackground }
            .navigationTitle(report.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Lightweight native Markdown block renderer (headings, bullets, inline emphasis) with zero third-party deps.
struct DiaryMarkdownView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    inlineText(text)
                        .font(level <= 2 ? .title3.bold() : .headline)
                        .padding(.top, level <= 2 ? 6 : 2)
                case .bullet(let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("•").foregroundStyle(Color.accentColor).fontWeight(.bold)
                        inlineText(text)
                            .font(.body)
                            .lineSpacing(4)
                    }
                case .paragraph(let text):
                    inlineText(text)
                        .font(.body)
                        .lineSpacing(4)
                }
            }
        }
        .textSelection(.enabled)
    }

    private enum Block {
        case heading(Int, String)
        case bullet(String)
        case paragraph(String)
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var paraLines: [String] = []
        func flushPara() {
            let joined = paraLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { result.append(.paragraph(joined)) }
            paraLines.removeAll()
        }
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flushPara()
                continue
            }
            if line.hasPrefix("### ") {
                flushPara()
                result.append(.heading(3, String(line.dropFirst(4))))
            } else if line.hasPrefix("## ") {
                flushPara()
                result.append(.heading(2, String(line.dropFirst(3))))
            } else if line.hasPrefix("# ") {
                flushPara()
                result.append(.heading(1, String(line.dropFirst(2))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flushPara()
                result.append(.bullet(String(line.dropFirst(2))))
            } else {
                paraLines.append(line)
            }
        }
        flushPara()
        return result
    }

    private func inlineText(_ s: String) -> Text {
        if let attr = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr)
        }
        return Text(s)
    }
}
