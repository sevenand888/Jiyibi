import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Native System TabView + Inset Center "+" & Morphing Glass Menu

struct ContentView: View {
    @EnvironmentObject var store: LedgerStore
    @EnvironmentObject var diaryStore: DiaryStore
    @ObservedObject private var modeStore = AIModeStore.shared
    @ObservedObject private var keyboard = KeyboardObserver.shared
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var centerMenuGlassNS

    private static let centerPlaceholderTag = 99
    private static let transparentTabImage: UIImage = {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        return renderer.image { _ in }
    }()

    @State private var rawRootBottomSafe: CGFloat = 0
    @State private var lastInnerTabBottom: CGFloat = 0
    @State private var measuredBarTopAboveSafe: CGFloat = CenterPlusTabBarMetrics.defaultBarTopAboveSafe
    @State private var showCenterMenu = false
    @State private var showAdd = false
    @State private var showVoiceSheet = false
    @State private var showChatSheet = false
    @State private var showFinanceAgent = false
    @State private var saverPromptFeature: String? = nil

    private var tabSelectionBinding: Binding<Int> {
        Binding(
            get: { diaryStore.selectedMainTab },
            set: { newValue in
                guard newValue != Self.centerPlaceholderTag else { return }
                if newValue != diaryStore.selectedMainTab {
                    UISelectionFeedbackGenerator().selectionChanged()
                }
                if showCenterMenu {
                    closeCenterMenu()
                }
                diaryStore.selectedMainTab = newValue
            }
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // The system renders the Liquid Glass capsule. The transparent center
            // slot reserves symmetric space for the inset action button.
            TabView(selection: tabSelectionBinding) {
                HomeView()
                    .reportTabBarInset()
                    .tabItem {
                        Label("本周期", systemImage: "calendar")
                    }
                    .tag(0)

                DiaryRootView()
                    .reportTabBarInset()
                    .tabItem {
                        Label("日记", systemImage: "book.pages.fill")
                    }
                    .badge(diaryStore.unreadReportsCount)
                    .tag(1)

                Color.clear
                    .tabItem {
                        Image(uiImage: Self.transparentTabImage)
                    }
                    .tag(Self.centerPlaceholderTag)
                    .accessibilityHidden(true)

                StatsView()
                    .reportTabBarInset()
                    .tabItem {
                        Label("统计", systemImage: "chart.pie.fill")
                    }
                    .tag(2)

                SettingsView()
                    .reportTabBarInset()
                    .tabItem {
                        Label("设置", systemImage: "gearshape.fill")
                    }
                    .tag(3)
            }
            .appGlassTabBarBehavior()
            .zIndex(0)

            // Preserve the existing sync banner clearance above the system bar.
            if store.isSyncing {
                syncProgressBanner
                    .padding(.horizontal, 16)
                    .padding(.bottom, keyboard.isVisible ? 12 : CenterPlusTabBarMetrics.syncBannerBottomPadding(barTop: measuredBarTopAboveSafe))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(10)
            }

            // Full-screen dim scrim: tapping any blank space collapses menu without triggering tabs
            if showCenterMenu && !keyboard.isVisible {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeCenterMenu()
                    }
                    .transition(.opacity)
                    .zIndex(20)
            }

            // The inset action and existing menu retain the shared system glass group.
            if !keyboard.isVisible {
                AppGlassGroup(spacing: 14) {
                    VStack(spacing: CenterPlusTabBarMetrics.menuSpacing) {
                        if showCenterMenu {
                            centerPlusMenu
                        }
                        centerPlusButton
                    }
                }
                .padding(.bottom, CenterPlusTabBarMetrics.plusBottomPadding(barTop: measuredBarTopAboveSafe))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .zIndex(30)
            }
        }
        .background {
            GeometryReader { rootGeo in
                Color.clear
                    .onAppear {
                        rawRootBottomSafe = rootGeo.safeAreaInsets.bottom
                        recomputeTabBarTop()
                    }
                    .onChange(of: rootGeo.safeAreaInsets.bottom) { _, next in
                        rawRootBottomSafe = next
                        recomputeTabBarTop()
                    }
            }
        }
        .onPreferenceChange(TabBarTopInsetPreferenceKey.self) { innerBottom in
            guard !keyboard.isVisible, innerBottom > 0 else { return }
            lastInnerTabBottom = innerBottom
            recomputeTabBarTop()
        }
        .animation(.spring, value: store.isSyncing)
        .onChange(of: diaryStore.selectedMainTab) { _, _ in
            if showCenterMenu {
                closeCenterMenu()
            }
        }
        .onChange(of: keyboard.isVisible) { _, visible in
            if visible && showCenterMenu {
                closeCenterMenu()
            }
        }
        .sheet(isPresented: $showAdd) { AddView() }
        .sheet(isPresented: $showVoiceSheet) { VoiceBookkeepingSheet() }
        .sheet(isPresented: $showChatSheet) { ChatView(showCloseButton: true) }
        .sheet(isPresented: $showFinanceAgent) { FinanceAgentView(showCloseButton: true) }
        .sheet(item: Binding(
            get: {
                diaryStore.homePendingBill.map {
                    PendingBox(
                        bill: $0,
                        aiWarning: diaryStore.homePendingBillWarning,
                        asrFallbackNotice: diaryStore.homePendingBillASRFallbackNotice
                    )
                }
            },
            set: {
                diaryStore.homePendingBill = $0?.bill
                if $0 == nil {
                    diaryStore.homePendingBillWarning = nil
                    diaryStore.homePendingBillASRFallbackNotice = nil
                }
            }
        )) { box in
            ConfirmBillView(
                bill: box.bill,
                source: "chat",
                title: "确认这笔账",
                aiWarning: box.aiWarning,
                asrFallbackNotice: box.asrFallbackNotice
            )
        }
        .aiSaverModeAlert(featureName: $saverPromptFeature)
    }

    private var syncProgressBanner: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(store.syncProgress.isEmpty ? "同步中…" : store.syncProgress)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if let started = store.syncStartedAt {
                        Text("\(max(0, Int(context.date.timeIntervalSince(started)))) 秒")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: min(max(store.syncProgressValue, 0), 1))
                    .tint(AppGlassTheme.centerAccent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .appGlassControl(
                in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                material: .regular,
                interactive: false,
                withShadow: true,
                shadowRadius: 12,
                shadowY: 4
            )
        }
    }

    private var centerPlusButton: some View {
        let size = CenterPlusTabBarMetrics.plusButtonSize
        let tintAlpha = showCenterMenu ? 0.24 : (colorScheme == .dark ? 0.18 : 0.14)
        return Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                showCenterMenu.toggle()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(AppGlassTheme.centerAccent)
                .rotationEffect(.degrees(showCenterMenu ? 45 : 0))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .appGlassControl(
            in: Circle(),
            tint: AppGlassTheme.centerButtonTint,
            tintOpacity: tintAlpha,
            interactive: true,
            withShadow: true,
            shadowRadius: 4,
            shadowY: 1
        )
        .appGlassID("center_plus", in: centerMenuGlassNS)
        .accessibilityLabel(showCenterMenu ? "关闭记账菜单" : "打开记账菜单")
    }

    private var centerPlusMenu: some View {
        VStack(spacing: 10) {
            centerMenuItem(id: "menu_agent", title: "财务 agent 问账", symbol: "chart.bar.doc.horizontal.fill", tint: AppGlassTheme.menuAgentTint) {
                closeCenterMenu()
                guard modeStore.mode.allowsManualPureAI else {
                    saverPromptFeature = "财务 agent 问账"
                    return
                }
                showFinanceAgent = true
            }
            centerMenuItem(id: "menu_manual", title: "手动记一笔", symbol: "square.and.pencil", tint: AppGlassTheme.menuManualTint) {
                closeCenterMenu()
                showAdd = true
            }
            centerMenuItem(id: "menu_chat", title: "文字 / AI 记账", symbol: "bubble.left.and.bubble.right.fill", tint: AppGlassTheme.menuChatTint) {
                closeCenterMenu()
                showChatSheet = true
            }
            centerMenuItem(id: "menu_voice", title: "语音记账", symbol: "mic.fill", tint: AppGlassTheme.menuVoiceTint) {
                closeCenterMenu()
                showVoiceSheet = true
            }
        }
    }

    private func centerMenuItem(id: String, title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(tint, in: Circle())
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.leading, 8)
            .padding(.trailing, 18)
            .padding(.vertical, 7)
            .frame(minWidth: 216, minHeight: 50)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .appGlassControl(
            in: Capsule(),
            material: .regular,
            interactive: true,
            withShadow: true,
            shadowRadius: 8,
            shadowY: 3
        )
        .appGlassID(id, in: centerMenuGlassNS)
        .appGlassMatchedTransition()
        .accessibilityLabel(title)
    }

    private func recomputeTabBarTop() {
        guard !keyboard.isVisible, lastInnerTabBottom > 0 else { return }
        let computed = lastInnerTabBottom - rawRootBottomSafe
        if computed >= 40 && computed <= 76 {
            measuredBarTopAboveSafe = computed
        }
    }

    private func closeCenterMenu() {
        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
            showCenterMenu = false
        }
    }
}
