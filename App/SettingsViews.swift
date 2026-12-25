import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Settings

// MARK: - Settings (Ultra-minimal Level-1 Entry List + Streamlined Level-2 Subpages)

private typealias SettingsToastTone = AppToastKind
private typealias SettingsToastController = AppToastController

private struct SettingsToastOverlayModifier: ViewModifier {
    @ObservedObject var toast: SettingsToastController

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if !toast.message.isEmpty {
                    Text(toast.message)
                        .font(.subheadline.bold())
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .appGlassToast(tint: toast.tint)
                        .padding(.horizontal, 20)
                        .padding(.bottom, CenterPlusTabBarMetrics.toastBottomPadding)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .toastDismissGestures(direction: .down) { toast.clear() }
                }
            }
            .animation(.spring, value: toast.message)
    }
}

private extension View {
    func settingsToast(_ toast: SettingsToastController) -> some View {
        modifier(SettingsToastOverlayModifier(toast: toast))
    }
}

enum SettingsRoute: Hashable {
    case ai
    case accountSync
    case bookkeeping
    case diary
    case appearanceNotifications
    case about
    case supportAuthor
    case categoryManager
    case recurringRules
    case templateManager
    case categoryRules
    case pendingQueue
    case statementImport
    case diaryOSS
}

struct SettingsView: View {
    @EnvironmentObject var store: LedgerStore
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var modeStore = AIModeStore.shared
    @ObservedObject private var asrStatus = ASRStatusStore.shared
    @ObservedObject private var reviewStore = PendingReviewStore.shared
    @AppStorage("appAppearance") private var appAppearanceRaw = AppAppearance.system.rawValue

    @StateObject private var toast = SettingsToastController()
    @State private var navPath: [SettingsRoute] = []
    @State private var activeProviderSnapshot: AIProvider = .deepseek
    @State private var activeProviderNameSnapshot: String = "DeepSeek"
    @State private var asrChoiceSnapshot: ASRProvider = .qwen

    private var aiSummary: String {
        let providerLabel = activeProviderNameSnapshot
        let modeLabel = modeStore.mode.shortTitle
        let resolvedASR = AIParser.effectiveASRProvider(asrChoice: asrChoiceSnapshot, chatProvider: activeProviderSnapshot)
        if resolvedASR == .qwen, asrStatus.activeFallbackReason != nil {
            return "\(providerLabel) · 兜底DS · \(modeLabel)"
        }
        return "\(providerLabel) · \(modeLabel)"
    }

    private var syncSummary: String {
        if store.isSyncing { return "同步中" }
        let hasToken = !Keychain.get("apiToken").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasToken && store.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "未配置"
        }
        if store.unsyncedCount > 0 { return "待同步 \(store.unsyncedCount)" }
        return store.lastSyncAt > 0 ? "已同步" : "未同步"
    }

    private var bookkeepingSummary: String {
        if reviewStore.totalCount > 0 {
            return "待确认 \(reviewStore.totalCount)"
        }
        return store.budgetYuan > 0 ? yuan(store.budgetYuan) : "未设预算"
    }

    private var diarySummary: String {
        if diaryStore.isSyncing { return "同步中" }
        if !diaryStore.hasConfiguredToken { return "未配置" }
        if diaryStore.unsyncedCount > 0 { return "待传 \(diaryStore.unsyncedCount)" }
        return diaryStore.lastSyncAt > 0 ? "已同步" : "未同步"
    }

    private var appearanceSummary: String {
        (AppAppearance(rawValue: appAppearanceRaw) ?? .system).title
    }

    private var versionSummary: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.1"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "16"
        return "\(ver) (\(build))"
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                Section {
                    NavigationLink(value: SettingsRoute.ai) {
                        settingsRow(
                            symbol: "sparkles",
                            tint: AppGlassTheme.menuAgentTint,
                            title: "AI 设置",
                            summary: aiSummary,
                            highlight: modeStore.highlightSettingsSection
                        )
                    }
                }
                .appGlassRowBackground()

                Section {
                    NavigationLink(value: SettingsRoute.accountSync) {
                        settingsRow(
                            symbol: "arrow.triangle.2.circlepath",
                            tint: AppGlassTheme.centerAccent,
                            title: "账号与同步",
                            summary: syncSummary
                        )
                    }

                    NavigationLink(value: SettingsRoute.bookkeeping) {
                        settingsRow(
                            symbol: "yensign.circle",
                            tint: AppGlassTheme.menuManualTint,
                            title: "记账",
                            summary: bookkeepingSummary,
                            summaryTint: reviewStore.totalCount > 0 ? .orange : .secondary
                        )
                    }

                    NavigationLink(value: SettingsRoute.diary) {
                        settingsRow(
                            symbol: "book.pages",
                            tint: AppGlassTheme.menuVoiceTint,
                            title: "日记",
                            summary: diarySummary
                        )
                    }
                }
                .appGlassRowBackground()

                Section {
                    NavigationLink(value: SettingsRoute.appearanceNotifications) {
                        settingsRow(
                            symbol: "paintbrush",
                            tint: AppGlassTheme.menuChatTint,
                            title: "外观与通知",
                            summary: appearanceSummary
                        )
                    }

                    NavigationLink(value: SettingsRoute.about) {
                        settingsRow(
                            symbol: "info.circle",
                            tint: .secondary,
                            title: "关于",
                            summary: versionSummary
                        )
                    }

                    NavigationLink(value: SettingsRoute.supportAuthor) {
                        settingsRow(
                            symbol: "heart",
                            tint: AppGlassTheme.centerAccent,
                            title: "支持作者",
                            summary: "赞赏与联系"
                        )
                    }
                }
                .appGlassRowBackground()
            }
            .listStyle(.insetGrouped)
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .navigationTitle("设置")
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .ai:
                    AISettingsSubpage(toast: toast)
                case .accountSync:
                    AccountSyncSettingsSubpage(toast: toast)
                case .bookkeeping:
                    BookkeepingSettingsSubpage(toast: toast)
                case .diary:
                    DiarySettingsSubpage(toast: toast)
                case .appearanceNotifications:
                    AppearanceNotificationsSettingsSubpage(toast: toast)
                case .about:
                    AboutSettingsSubpage(toast: toast)
                case .supportAuthor:
                    SupportAuthorSettingsSubpage(toast: toast)
                case .categoryManager:
                    CategoryManagerSubpage(toast: toast)
                case .recurringRules:
                    RecurringRulesView()
                case .templateManager:
                    TemplateManagerView(showsCloseButton: false)
                case .categoryRules:
                    CategoryRulesView()
                case .pendingQueue:
                    PendingQueueView(useSettingsRoute: true)
                case .statementImport:
                    StatementImportView()
                case .diaryOSS:
                    DiaryOSSSettingsSubpage(showToast: { msg, ok in toast.show(msg, ok: ok) })
                }
            }
            .onAppear {
                refreshSummarySnapshots()
                consumeAISettingsRedirectIfNeeded()
            }
            .onChange(of: modeStore.highlightSettingsSection) { _, shouldOpen in
                if shouldOpen {
                    consumeAISettingsRedirectIfNeeded()
                }
            }
            .onChange(of: navPath) { _, path in
                if path.isEmpty { refreshSummarySnapshots() }
            }
        }
        // Single overlay at the NavigationStack level so every Settings route (including
        // CategoryManagerSubpage and DiaryOSSSettingsSubpage) shares one toast host.
        .settingsToast(toast)
    }

    private func consumeAISettingsRedirectIfNeeded() {
        guard modeStore.highlightSettingsSection else { return }
        modeStore.highlightSettingsSection = false
        guard navPath.last != .ai else { return }
        DispatchQueue.main.async {
            navPath = [.ai]
        }
    }

    private func refreshSummarySnapshots() {
        AIParser.migrateIfNeeded()
        activeProviderSnapshot = AIParser.currentProvider
        activeProviderNameSnapshot = AIParser.activeProviderDisplayName
        asrChoiceSnapshot = AIParser.asrProvider
    }

    private func settingsRow(
        symbol: String,
        tint: Color,
        title: String,
        summary: String,
        summaryTint: Color = .secondary,
        highlight: Bool = false
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
                .layoutPriority(1)
            Spacer(minLength: 8)
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(highlight ? AppGlassTheme.centerAccent : summaryTint)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct AISettingsSubpage: View {
    @ObservedObject var toast: SettingsToastController
    @StateObject private var modals = AISettingsModalPresenter()

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section("AI 模式") {
                    AIModeSettingsCard()
                }
                AISettingsSection(
                    showToast: { msg, ok in toast.show(msg, ok: ok) },
                    modals: modals,
                    onFocusField: { fieldId in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo(fieldId, anchor: .center)
                            }
                        }
                    }
                )
            }
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .scrollDismissesKeyboard(.interactively)
        }
        .background(KeyboardDismissOnTap())
        .navigationTitle("AI 设置")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(AISettingsModalAnchor(modals: modals))
    }
}

private struct AccountSyncSettingsSubpage: View {
    @EnvironmentObject var store: LedgerStore
    @ObservedObject var toast: SettingsToastController
    @AppStorage("webhookEnabled") private var webhookEnabled = false
    @AppStorage("webhookURL") private var webhookURL = ""

    @State private var tokenText = ""
    private enum Field: Hashable { case serverURL, token, webhook }
    @FocusState private var focusedField: Field?

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section("同步") {
                    Button {
                        focusedField = nil
                        dismissKeyboard()
                        toast.clear()
                        ServerSync.sync(store: store) { msg, ok in
                            toast.show(msg, ok: ok)
                        }
                    } label: {
                        HStack {
                            Text(store.isSyncing ? (store.syncProgress.isEmpty ? "同步中…" : store.syncProgress) : "立即同步")
                            if store.isSyncing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(store.isSyncing)

                    LabeledContent("上次同步", value: syncTimeText(store.lastSyncAt))
                    if store.unsyncedCount > 0 {
                        LabeledContent("待同步", value: "\(store.unsyncedCount) 笔")
                    }
                    if store.isSyncing {
                        ProgressView(value: min(max(store.syncProgressValue, 0), 1))
                    }
                }

                Section("记账服务器") {
                    TextField("服务器地址", text: $store.serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($focusedField, equals: .serverURL)
                        .id(Field.serverURL)
                    SecureField("API Token", text: $tokenText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .token)
                        .id(Field.token)
                    Button("保存 Token") {
                        let trimmed = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            toast.show("Token 为空，未修改原内容", ok: false)
                            focusedField = nil
                            return
                        }
                        let ok = Keychain.set(trimmed, key: "apiToken") && Keychain.get("apiToken") == trimmed
                        if ok {
                            tokenText = trimmed
                            toast.show("Token 已保存 ✓", ok: true)
                        } else {
                            toast.show("钥匙串写入失败", ok: false)
                        }
                        focusedField = nil
                        dismissKeyboard()
                    }
                }

                Section("Webhook") {
                    Toggle("新账单推送", isOn: $webhookEnabled)
                    TextField("https://...", text: $webhookURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($focusedField, equals: .webhook)
                        .id(Field.webhook)
                }

                Section("快捷指令") {
                    Button("导入「记账」快捷指令") {
                        if let url = Bundle.main.url(forResource: "Jiyibi", withExtension: "shortcut") {
                            let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                            UIApplication.shared.connectedScenes
                                .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
                                .first?.present(vc, animated: true)
                        }
                    }
                    .disabled(Bundle.main.url(forResource: "Jiyibi", withExtension: "shortcut") == nil)
                    if Bundle.main.url(forResource: "Jiyibi", withExtension: "shortcut") == nil {
                        Text("可在快捷指令 App 中添加「截屏」与记一笔的「截图记账」操作；开发者也可使用仓库脚本生成后重新构建。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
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
        .background(KeyboardDismissOnTap())
        .navigationTitle("账号与同步")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            tokenText = Keychain.get("apiToken")
        }
    }
}

private struct BookkeepingSettingsSubpage: View {
    @EnvironmentObject var store: LedgerStore
    @ObservedObject var toast: SettingsToastController
    @ObservedObject private var ruleStore = CategoryRuleStore.shared
    @ObservedObject private var reviewStore = PendingReviewStore.shared

    @State private var budgetText = ""
    @State private var exportJSONURL: URL?
    @State private var exportCSVURL: URL?
    @FocusState private var budgetFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section("周期与预算") {
                    Stepper("起始日：每月 \(store.cycleStartDay) 号", value: $store.cycleStartDay, in: 1...28)
                    HStack {
                        Text("预算 ¥")
                        TextField("输入金额", text: $budgetText)
                            .keyboardType(.decimalPad)
                            .focused($budgetFocused)
                        Button("保存") {
                            let trimmed = budgetText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                store.budgetYuan = 0
                                toast.show("预算已清空", ok: true)
                            } else if let val = parseNonNegativeAmount(trimmed) {
                                store.budgetYuan = val
                                budgetText = val > 0 ? String(format: val.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.2f", val) : ""
                                toast.show("预算已保存：\(yuan(val)) ✓", ok: true)
                            } else {
                                toast.show("请输入数字", ok: false)
                            }
                            budgetFocused = false
                            dismissKeyboard()
                        }
                        .buttonStyle(.borderless)
                    }
                    .id("budget-row")
                }

                Section("规则与工具") {
                    NavigationLink(value: SettingsRoute.categoryManager) {
                        HStack {
                            Label("分类管理", systemImage: "square.grid.2x2")
                            Spacer(minLength: 8)
                            Text("\(store.categories(for: .expense).count + store.categories(for: .income).count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    NavigationLink(value: SettingsRoute.recurringRules) {
                        Label("固定支出", systemImage: "repeat")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    NavigationLink(value: SettingsRoute.templateManager) {
                        Label("常用模板", systemImage: "bolt")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    NavigationLink(value: SettingsRoute.categoryRules) {
                        HStack {
                            Label("分类规则", systemImage: "list.bullet.rectangle")
                            Spacer(minLength: 8)
                            Text("\(ruleStore.activeRules.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    NavigationLink(value: SettingsRoute.pendingQueue) {
                        HStack {
                            Label("待确认队列", systemImage: "checklist.unchecked")
                            Spacer(minLength: 8)
                            if reviewStore.totalCount > 0 {
                                Text("\(reviewStore.totalCount)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange, in: Capsule())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    NavigationLink(value: SettingsRoute.statementImport) {
                        Label("对账导入", systemImage: "doc.text.magnifyingglass")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }

                Section("备份导出") {
                    Button("导出 JSON") {
                        if let data = try? JSONEncoder().encode(store.txs) {
                            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-export.json")
                            try? data.write(to: url)
                            exportJSONURL = url
                            toast.show("JSON 已生成 ✓", ok: true)
                        } else {
                            toast.show("JSON 导出失败", ok: false)
                        }
                    }
                    if let exportJSONURL {
                        ShareLink(item: exportJSONURL) { Label("分享 JSON", systemImage: "square.and.arrow.up") }
                    }
                    Button("导出 CSV") {
                        let data = store.exportCSV()
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-export.csv")
                        do {
                            try data.write(to: url)
                            exportCSVURL = url
                            toast.show("CSV 已生成 ✓", ok: true)
                        } catch {
                            toast.show("CSV 导出失败", ok: false)
                        }
                    }
                    if let exportCSVURL {
                        ShareLink(item: exportCSVURL) { Label("分享 CSV", systemImage: "tablecells") }
                    }
                }
            }
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: budgetFocused) { _, focused in
                if focused {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("budget-row", anchor: .center)
                        }
                    }
                }
            }
        }
        .background(KeyboardDismissOnTap())
        .navigationTitle("记账")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { budgetFocused = false; dismissKeyboard() }
            }
        }
        .onAppear {
            if store.budgetYuan > 0 {
                budgetText = store.budgetYuan.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", store.budgetYuan)
                    : String(format: "%.2f", store.budgetYuan)
            } else {
                budgetText = ""
            }
        }
    }
}

private struct CategoryManagerSubpage: View {
    @EnvironmentObject private var store: LedgerStore
    @ObservedObject var toast: SettingsToastController
    @ObservedObject private var appearance = CategoryAppearanceStore.shared
    @State private var catType: TxType = .expense
    @State private var editor: CategoryEditRequest?

    var body: some View {
        let current = store.categories(for: catType)
        let families = CategoryHierarchy.families(available: current, type: catType, appearances: appearance.entries)
        List {
            Section {
                Picker("分类类型", selection: $catType) {
                    ForEach(TxType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Button { editor = CategoryEditRequest(type: catType, category: nil) } label: {
                    Label("新增分类", systemImage: "plus.circle.fill")
                }
            } footer: { Text("点击分类可修改图标与所属类别，左滑可删除。") }
            ForEach(families) { family in
                Section(family.name) {
                    ForEach(family.categories, id: \.self) { category in
                        Button { editor = CategoryEditRequest(type: catType, category: category) } label: {
                            HStack(spacing: 12) {
                                CategoryIconBadge(category: category, type: catType, size: 32)
                                Text(CategoryHierarchy.leaf(category)).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) {
                                if store.removeCategory(category, type: catType) {
                                    appearance.remove(category: category, type: catType)
                                    toast.show("已删除分类，已有账单保留", ok: true)
                                } else { toast.show("至少保留一个分类", ok: false) }
                            } label: { Label("删除", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .navigationTitle("分类管理")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editor) { request in
            CategoryEditorSheet(type: request.type, existing: request.category) { toast.show("分类已保存", ok: true) }
        }
    }
}

private struct CategoryEditRequest: Identifiable {
    let id = UUID()
    let type: TxType
    let category: String?
}

private struct DiarySettingsSubpage: View {
    @ObservedObject var toast: SettingsToastController

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                DiarySettingsSection(
                    showToast: { msg, ok in toast.show(msg, ok: ok) },
                    includeReminderToggles: false,
                    showOSSLink: true
                ) { fieldId in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(fieldId, anchor: .center)
                        }
                    }
                }
            }
            .appGlassListCanvas()
            .floatingTabBarScrollClearance()
            .scrollDismissesKeyboard(.interactively)
        }
        .background(KeyboardDismissOnTap())
        .navigationTitle("日记")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AppearanceNotificationsSettingsSubpage: View {
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject var toast: SettingsToastController
    @AppStorage("appAppearance") private var appAppearanceRaw = AppAppearance.system.rawValue
    @State private var reminderTime = Date()

    var body: some View {
        Form {
            Section("外观") {
                Picker("主题", selection: $appAppearanceRaw) {
                    ForEach(AppAppearance.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("通知") {
                Toggle("每晚记日记提醒", isOn: $diaryStore.nightlyReminderEnabled)
                if diaryStore.nightlyReminderEnabled {
                    DatePicker("提醒时间", selection: $reminderTime, displayedComponents: .hourAndMinute)
                        .onChange(of: reminderTime) { _, newDate in
                            let comps = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                            diaryStore.nightlyReminderHour = comps.hour ?? 22
                            diaryStore.nightlyReminderMinute = comps.minute ?? 30
                        }
                }
                Toggle("周日 08:30 周分析提醒", isOn: $diaryStore.weeklyReminderEnabled)

                Button("发送测试通知") {
                    Notifier.requestAuth()
                    Notifier.send(title: "记一笔通知正常", body: "本地通知工作正常")
                    toast.show("已发送测试通知", ok: true)
                }
            }
        }
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .navigationTitle("外观与通知")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            var comps = DateComponents()
            comps.hour = diaryStore.nightlyReminderHour
            comps.minute = diaryStore.nightlyReminderMinute
            reminderTime = Calendar.current.date(from: comps) ?? Date()
        }
    }
}

private struct SupportAuthorSettingsSubpage: View {
    @ObservedObject var toast: SettingsToastController

    private let wechat = "hs888p"
    private let email = "sevenand888@gmail.com"

    var body: some View {
        Form {
            Section {
                VStack(spacing: 16) {
                    Image("SupportAuthor")
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 360)
                        .accessibilityLabel("作者赞赏码")

                    Text("感谢你使用记一笔。你的支持，会帮助它持续成长。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .appGlassRowBackground()

            Section("联系作者") {
                Button {
                    copy(wechat, message: "微信号已复制")
                } label: {
                    HStack {
                        Text("微信")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        Text(wechat)
                        Image(systemName: "doc.on.doc")
                    }
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("复制微信号 \(wechat)")
                .accessibilityHint("轻点复制到剪贴板")

                Button {
                    copy(email, message: "邮箱已复制")
                } label: {
                    HStack {
                        Text("邮箱")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        Text(verbatim: email)
                            .multilineTextAlignment(.trailing)
                        Image(systemName: "doc.on.doc")
                    }
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("复制邮箱 \(email)")
                .accessibilityHint("轻点复制到剪贴板")

                Link(destination: URL(string: "mailto:\(email)")!) {
                    Label("发送邮件", systemImage: "envelope")
                }
            }
            .appGlassRowBackground()
        }
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .navigationTitle("支持作者")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func copy(_ value: String, message: String) {
        UIPasteboard.general.string = value
        toast.show(message, ok: true)
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

private struct AboutSettingsSubpage: View {
    @ObservedObject var toast: SettingsToastController
    @State private var queueCounts = ScreenshotQueueCounts()
    @State private var logText = ""
    @State private var isRetrying = false

    var body: some View {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.1"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "30"
        let bundleId = Bundle.main.bundleIdentifier ?? "org.jiyibi.app"

        Form {
            Section {
                LabeledContent("版本", value: "\(ver) (build \(build))")
                LabeledContent("Bundle ID", value: bundleId)
            }
            Section("截图队列") {
                LabeledContent("数据", value: "本地优先 · 密钥存钥匙串")
                if UserDefaults.standard.integer(forKey: "txSemanticsMigrationVersion") >= 1 {
                    LabeledContent("商户/商品字段整理", value: "已修正 \(UserDefaults.standard.integer(forKey: "txSemanticsMigrationChangedCount")) 笔")
                }
                LabeledContent("待处理", value: "\(queueCounts.pending) 笔")
                LabeledContent("处理中", value: "\(queueCounts.running) 笔")
                LabeledContent("待确认", value: "\(queueCounts.awaitingConfirmation) 笔")
                LabeledContent("待人工", value: "\(queueCounts.needsManual) 笔")
                Button {
                    retryAll()
                } label: {
                    HStack {
                        Label("立即重试全部", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if isRetrying { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isRetrying)
            }
            Section {
                Text(logText.isEmpty ? "暂无记录" : logText)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
            } header: {
                HStack {
                    Text("快捷指令最近日志（已脱敏）")
                    Spacer()
                    Button("刷新") { reload() }
                        .font(.caption)
                        .textCase(nil)
                }
            }
        }
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
    }

    private func reload() {
        queueCounts = ScreenshotQueue.counts()
        logText = ScreenshotQueue.recentLog()
    }

    private func retryAll() {
        guard !isRetrying else { return }
        if AIModeStore.current == .saver && !AIParser.hasDeepSeekAPIKey {
            toast.show("省钱模式未配置 DeepSeek Key，请先填写或切换模式", ok: false)
            return
        }
        isRetrying = true
        Task {
            let result = await ScreenshotQueueProcessor.retryAllNow()
            await MainActor.run {
                isRetrying = false
                reload()
                if result.deferredForIdle {
                    toast.show("省钱模式仅在充电+Wi-Fi 闲时用 DeepSeek 补解析；可切换模式立即重试", ok: false)
                } else if result.requeued == 0 {
                    toast.show("没有待重试的截图任务", ok: true)
                } else if result.succeededAll && result.remainingPending == 0 {
                    toast.show("已重试 \(result.requeued) 笔任务", ok: true)
                } else {
                    toast.show("已触发重试 \(result.requeued) 笔，仍有 \(result.remainingPending) 笔待处理", ok: false)
                }
            }
        }
    }
}
