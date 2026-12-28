import Foundation
import SwiftUI
import UIKit

// MARK: - Three-Tier AI Mode (replaces legacy idle/realtime switch in 0.6.0, updated in 0.7.1 build 25)
// - saver:    Local rules + Apple on-device Speech + local confirmation card; zero sync shortcut AI.
//             Queued unresolved screenshots ONLY backfill on idle (charging + Wi-Fi) via DeepSeek Key
//             (without DeepSeek Key -> straight to manual confirmation queue).
// - balanced: Default. Shortcut OCR tries AI inside 22s wall-clock budget; timeouts auto-retry via
//             BGProcessingTask (requiresExternalPower=false) + foreground catch-up. Auto digests stay idle.
// - ai:       Never weaker than balanced: same auto background + foreground retry, plus manual
//             "Retry All" in queue/Settings. Manual AI actions run anytime; auto digests stay idle.

enum AIMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case saver = "saver"
    case balanced = "balanced"
    case ai = "ai"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .saver: return "省钱"
        case .balanced: return "常规"
        case .ai: return "AI 模式"
        }
    }

    var shortTitle: String {
        switch self {
        case .saver: return "省钱"
        case .balanced: return "常规"
        case .ai: return "AI"
        }
    }

    var badge: String {
        switch self {
        case .saver: return "本地+闲时DS"
        case .balanced: return "默认"
        case .ai: return "积极重试"
        }
    }

    var shortSubtitle: String {
        switch self {
        case .saver:
            return "平时全本地不临时调 AI；未解出的截图仅在充电+Wi-Fi 闲时用 DeepSeek Key 补解析（无 Key 进人工确认）。"
        case .balanced:
            return "识图预算内即时 AI，超时自动后台与回前台补跑；整理稿与周总结闲时。"
        case .ai:
            return "同常规自动后台与回前台补跑，队列/设置可一键立即重试全部；自动整理稿仍闲时。"
        }
    }

    var symbol: String {
        switch self {
        case .saver: return "leaf.fill"
        case .balanced: return "bolt.circle.fill"
        case .ai: return "sparkles"
        }
    }

    var tint: Color {
        switch self {
        case .saver:
            return Color(UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0x6E / 255.0, green: 0xA0 / 255.0, blue: 0x8C / 255.0, alpha: 1.0)
                    : UIColor(red: 0x4A / 255.0, green: 0x76 / 255.0, blue: 0x65 / 255.0, alpha: 1.0)
            })
        case .balanced:
            return Color(UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0x62 / 255.0, green: 0x84 / 255.0, blue: 0xA2 / 255.0, alpha: 1.0)
                    : UIColor(red: 0x3A / 255.0, green: 0x56 / 255.0, blue: 0x70 / 255.0, alpha: 1.0)
            })
        case .ai:
            return Color(UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0x8E / 255.0, green: 0x87 / 255.0, blue: 0xB4 / 255.0, alpha: 1.0)
                    : UIColor(red: 0x62 / 255.0, green: 0x5D / 255.0, blue: 0x82 / 255.0, alpha: 1.0)
            })
        }
    }

    /// True when important interactive AI calls (OCR parsing, chat/correction, cloud ASR, diary card) are allowed.
    var allowsInteractiveAI: Bool {
        self != .saver
    }

    /// True when manual pure-AI actions (finance agent, manual daily digest, statement AI batch classify) are allowed.
    var allowsManualPureAI: Bool {
        self != .saver
    }

    /// True when idle background automation (04:00 / charging+WiFi digest catch-up) is allowed.
    var allowsAutoIdleAI: Bool {
        self != .saver
    }

    /// True when shortcut intent may attempt synchronous AI parsing within the 22s wall-clock budget.
    var allowsSyncShortcutAI: Bool {
        self != .saver
    }

    /// True when queued screenshots auto-retry in background/foreground without requiring charging + Wi-Fi.
    var allowsImmediateQueueRetry: Bool {
        self != .saver
    }

    /// True when saver mode backfills queued unresolved screenshots on charging + Wi-Fi using DeepSeek Key.
    var allowsIdleDeepSeekBackfill: Bool {
        self == .saver
    }

    /// True when manual "Retry All" runs immediately using the active AI provider.
    var allowsManualQueueRetryAll: Bool {
        self != .saver
    }

    /// Whether BGProcessingTask requires external power for queued screenshots.
    var queueBGRequiresExternalPower: Bool {
        self == .saver
    }
}

final class AIModeStore: ObservableObject {
    static let shared = AIModeStore()

    static let defaultsKey = "aiMode_v060"
    static let migratedKey = "aiModeMigrated_v060"
    private static let legacyOrganizeTimingKey = "diaryOrganizeTiming"
    private static let legacyAIEnabledKey = "aiEnabled"

    @Published var mode: AIMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
            // Keep legacy key synced so any existing helper reading `aiEnabled` stays consistent.
            UserDefaults.standard.set(mode != .saver, forKey: Self.legacyAIEnabledKey)
        }
    }

    /// Set true when a pure-AI feature jumps user to Settings so Settings highlights/scrolls to the mode picker.
    @Published var highlightSettingsSection: Bool = false

    private init() {
        Self.migrateIfNeeded()
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AIMode.balanced.rawValue
        self.mode = AIMode(rawValue: raw) ?? .balanced
    }

    static func migrateIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedKey) else { return }

        if defaults.string(forKey: defaultsKey) == nil {
            let hasLegacyEnabled = defaults.object(forKey: legacyAIEnabledKey) != nil
            let legacyEnabled = defaults.bool(forKey: legacyAIEnabledKey)
            let legacyTiming = defaults.string(forKey: legacyOrganizeTimingKey) ?? ""

            let migrated: AIMode
            if hasLegacyEnabled && !legacyEnabled {
                migrated = .saver
            } else if legacyTiming == "realtime" {
                // Users who previously chose "随时调用" migrate to AI mode (auto still idle in 0.6.0).
                migrated = .ai
            } else {
                // Default by default decision.
                migrated = .balanced
            }
            defaults.set(migrated.rawValue, forKey: defaultsKey)
            defaults.set(migrated != .saver, forKey: legacyAIEnabledKey)
        }
        // Remove obsolete idle/realtime switch setting after migrating it.
        defaults.removeObject(forKey: legacyOrganizeTimingKey)
        defaults.set(true, forKey: migratedKey)
    }

    static var current: AIMode {
        migrateIfNeeded()
        let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? AIMode.balanced.rawValue
        return AIMode(rawValue: raw) ?? .balanced
    }

    /// Switches to Settings tab and requests scrolling to the AI Mode matrix card.
    @MainActor
    func openSettingsForAIMode() {
        highlightSettingsSection = true
        DiaryStore.shared.selectedMainTab = 3
    }
}

// MARK: - Minimalist Glass Sliding Mode Switch (details hidden inside "?" / long-press)

struct AIModeSettingsCard: View {
    @ObservedObject private var modeStore = AIModeStore.shared
    @Environment(\.colorScheme) private var colorScheme

    private enum TrackDragState: Equatable {
        case idle
        case rejected
        case active(startIndex: Int, offsetX: CGFloat)
    }

    @State private var showDetails = false
    @GestureState private var dragState: TrackDragState = .idle
    @State private var lastDragEndTime: TimeInterval = 0
    @State private var lastLongPressTime: TimeInterval = 0

    private let modes = AIMode.allCases
    private let trackPadding: CGFloat = 4
    private let controlHeight: CGFloat = 46

    private var selectedIndex: Int {
        modes.firstIndex(of: modeStore.mode) ?? 1
    }

    private var isDragging: Bool {
        if case .active = dragState { return true }
        return false
    }

    private var isDragRejected: Bool {
        dragState == .rejected
    }

    var body: some View {
        HStack(spacing: 10) {
            slidingGlassTrack
                .frame(height: controlHeight)

            Button {
                showDetails = true
            } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .appGlassControl(in: Circle(), interactive: true)
            .frame(height: controlHeight)
            .accessibilityLabel("查看三档模式区别")
            .popover(isPresented: $showDetails, arrowEdge: .top) {
                detailsPopover
                    .presentationCompactAdaptation(.popover)
            }
        }
        .padding(.vertical, 2)
    }

    private var slidingGlassTrack: some View {
        GeometryReader { geo in
            let innerWidth = max(0, geo.size.width - trackPadding * 2)
            let segmentWidth = innerWidth / CGFloat(max(1, modes.count))
            let maxOffset = max(0, segmentWidth * CGFloat(modes.count - 1))
            let baseIndex: Int = {
                if case .active(let startIndex, _) = dragState { return startIndex }
                return selectedIndex
            }()
            let activeOffsetX: CGFloat = {
                if case .active(_, let offsetX) = dragState { return offsetX }
                return 0
            }()
            let baseOffset = segmentWidth * CGFloat(baseIndex)
            let thumbOffset = min(max(0, baseOffset + activeOffsetX), maxOffset)
            let hoveredIndex = segmentWidth > 0
                ? min(max(0, Int((thumbOffset / segmentWidth).rounded())), modes.count - 1)
                : selectedIndex
            let activeMode = modes[hoveredIndex]

            ZStack(alignment: .leading) {
                // Layer 0: recessed track well
                AppGlassTrackWell()
                    .zIndex(0)

                // Layer 1: isolated clear Liquid Glass thumb container (strictly below text overlay)
                AppGlassGroup(spacing: 4) {
                    AppGlassSelectedThumb(shape: Capsule(), tint: activeMode.tint, isEmphasized: isDragging)
                        .frame(width: max(0, segmentWidth), height: max(0, controlHeight - trackPadding * 2))
                        .offset(x: trackPadding + thumbOffset)
                        .scaleEffect(isDragging ? 1.04 : 1.0)
                        .animation(isDragging ? nil : .spring(response: 0.30, dampingFraction: 0.80), value: thumbOffset)
                        .animation(.easeOut(duration: 0.14), value: isDragging)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .allowsHitTesting(false)
                .zIndex(1)
            }
            // Layer 2: crisp text outside any GlassEffectContainer so clear glass never refracts labels
            .overlay {
                HStack(spacing: 0) {
                    ForEach(Array(modes.enumerated()), id: \.element.id) { idx, m in
                        let isActive = idx == hoveredIndex
                        Text(m.shortTitle)
                            .font(.subheadline.weight(isActive ? .semibold : .medium))
                            .foregroundStyle(isActive ? m.tint : Color.primary.opacity(colorScheme == .dark ? 0.66 : 0.60))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectMode(m)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(m.title)
                            .accessibilityAddTraits(modeStore.mode == m ? [.isButton, .isSelected] : [.isButton])
                            .accessibilityAction {
                                selectMode(m)
                            }
                    }
                }
                .padding(trackPadding)
                .compositingGroup()
            }
            .contentShape(Capsule())
            .simultaneousGesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .local)
                    .updating($dragState) { value, state, _ in
                        switch state {
                        case .rejected:
                            return
                        case .idle:
                            // Let vertical Form scrolling proceed naturally; @GestureState auto-resets if cancelled
                            if abs(value.translation.width) >= abs(value.translation.height) {
                                let startIdx = segmentIndex(forX: value.startLocation.x, segmentWidth: segmentWidth)
                                state = .active(startIndex: startIdx, offsetX: value.translation.width)
                            } else {
                                state = .rejected
                            }
                        case .active(let startIdx, _):
                            state = .active(startIndex: startIdx, offsetX: value.translation.width)
                        }
                    }
                    .onEnded { value in
                        guard abs(value.translation.width) >= abs(value.translation.height) else { return }
                        lastDragEndTime = Date.timeIntervalSinceReferenceDate
                        let startIdx = segmentIndex(forX: value.startLocation.x, segmentWidth: segmentWidth)
                        let rawOffset = segmentWidth * CGFloat(startIdx) + value.translation.width
                        let clamped = min(max(0, rawOffset), maxOffset)
                        let targetIdx = segmentWidth > 0
                            ? min(max(0, Int((clamped / segmentWidth).rounded())), modes.count - 1)
                            : selectedIndex
                        let chosen = modes[targetIdx]
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            if modeStore.mode != chosen {
                                UISelectionFeedbackGenerator().selectionChanged()
                                modeStore.mode = chosen
                            }
                        }
                    }
            )
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.55)
                    .onEnded { _ in
                        guard !isDragging, !isDragRejected else { return }
                        lastLongPressTime = Date.timeIntervalSinceReferenceDate
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showDetails = true
                    }
            )
        }
    }

    private func segmentIndex(forX x: CGFloat, segmentWidth: CGFloat) -> Int {
        guard segmentWidth > 0 else { return selectedIndex }
        let raw = Int(((x - trackPadding) / segmentWidth).rounded(.down))
        return min(max(0, raw), modes.count - 1)
    }

    private func selectMode(_ m: AIMode) {
        let now = Date.timeIntervalSinceReferenceDate
        guard !isDragging, !showDetails, now - lastDragEndTime > 0.15, now - lastLongPressTime > 0.35 else { return }
        guard modeStore.mode != m else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
            modeStore.mode = m
        }
    }

    private var detailsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("模式说明")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("完成") { showDetails = false }
                    .font(.caption.weight(.semibold))
            }

            VStack(spacing: 0) {
                matrixRow(label: "功能", c1: "省钱", c2: "常规", c3: "AI", isHeader: true)
                Divider()
                matrixRow(label: "快捷指令识图", c1: "本地", c2: "预算内", c3: "预算内")
                Divider()
                matrixRow(label: "截图队列补跑", c1: "闲时DS", c2: "自动", c3: "自动+手动")
                Divider()
                matrixRow(label: "对话/纠错/确认卡", c1: "本地", c2: "即时", c3: "即时")
                Divider()
                matrixRow(label: "语音转写", c1: "离线", c2: "云端", c3: "云端")
                Divider()
                matrixRow(label: "问一问/AI补全", c1: "提示", c2: "即时", c3: "即时")
                Divider()
                matrixRow(label: "手动整理稿", c1: "提示", c2: "可点", c3: "随时")
                Divider()
                matrixRow(label: "自动整理/周总结", c1: "不调", c2: "闲时", c3: "闲时")
            }
            .appGlassSurface(cornerRadius: 12)

            Text("省钱模式下，快捷指令同步不调 AI；未解出的截图仅在充电+Wi-Fi 闲时使用 DeepSeek Key 补解析（不调用当前选中的其他高价模型），无 DeepSeek Key 则直接进人工待确认队列。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 296)
    }

    private func matrixRow(label: String, c1: String, c2: String, c3: String, isHeader: Bool = false) -> some View {
        let active = modeStore.mode
        return HStack(spacing: 4) {
            Text(label)
                .font(isHeader ? .caption2.weight(.semibold) : .caption2)
                .foregroundStyle(isHeader ? Color.secondary : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
            cell(c1, highlighted: active == .saver, isHeader: isHeader, tint: AIMode.saver.tint)
            cell(c2, highlighted: active == .balanced, isHeader: isHeader, tint: AIMode.balanced.tint)
            cell(c3, highlighted: active == .ai, isHeader: isHeader, tint: AIMode.ai.tint)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isHeader ? 6 : 5)
    }

    private func cell(_ text: String, highlighted: Bool, isHeader: Bool, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(highlighted || isHeader ? .semibold : .regular))
            .foregroundStyle(highlighted ? tint : (isHeader ? Color.secondary : Color.secondary.opacity(0.85)))
            .frame(width: 50, alignment: .center)
            .padding(.vertical, 2)
            .background(highlighted ? tint.opacity(0.12) : Color.clear, in: Capsule())
    }
}

// MARK: - Reusable Saver-Mode Upgrade Prompt Alert Modifier

struct AISaverModePromptModifier: ViewModifier {
    @Binding var featureName: String?
    var onBeforeOpenSettings: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content.alert(
            "当前为「省钱」模式",
            isPresented: Binding(
                get: { featureName != nil },
                set: { if !$0 { featureName = nil } }
            )
        ) {
            Button("去设置切换模式") {
                featureName = nil
                onBeforeOpenSettings?()
                AIModeStore.shared.openSettingsForAIMode()
            }
            Button("知道了", role: .cancel) { featureName = nil }
        } message: {
            Text("「\(featureName ?? "此功能")」需要调用 AI。省钱模式下除闲时（充电+Wi-Fi）用 DeepSeek Key 补解析截图外，不会发起其他网络 AI 请求。切换到「常规」或「AI 模式」即可使用。")
        }
    }
}

extension View {
    func aiSaverModeAlert(featureName: Binding<String?>, onBeforeOpenSettings: (() -> Void)? = nil) -> some View {
        modifier(AISaverModePromptModifier(featureName: featureName, onBeforeOpenSettings: onBeforeOpenSettings))
    }
}
