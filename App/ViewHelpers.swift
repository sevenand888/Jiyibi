import SwiftUI
import Charts
import PhotosUI
import UIKit

// MARK: - Helpers

func parsePositiveAmount(_ text: String) -> Double? {
    let cleaned = text
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "，", with: "")
        .replacingOccurrences(of: ",", with: "")
    guard let v = Double(cleaned), v.isFinite, v > 0 else { return nil }
    return v
}

func parseNonNegativeAmount(_ text: String) -> Double? {
    let cleaned = text
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "，", with: "")
        .replacingOccurrences(of: ",", with: "")
    guard let v = Double(cleaned), v.isFinite, v >= 0 else { return nil }
    return v
}

func shortDate(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日"
    return f.string(from: d)
}

func shortDateTime(_ d: Date, referenceDate: Date = Date(), timeZone: TimeZone = .current) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let timeFmt = DateFormatter()
    timeFmt.locale = Locale(identifier: "zh_CN")
    timeFmt.timeZone = timeZone
    timeFmt.dateFormat = "HH:mm"
    let timeText = timeFmt.string(from: d)
    if cal.isDate(d, inSameDayAs: referenceDate) {
        return "今天 \(timeText)"
    }
    if let yesterday = cal.date(byAdding: .day, value: -1, to: referenceDate),
       cal.isDate(d, inSameDayAs: yesterday) {
        return "昨天 \(timeText)"
    }
    let dateFmt = DateFormatter()
    dateFmt.locale = Locale(identifier: "zh_CN")
    dateFmt.timeZone = timeZone
    if cal.component(.year, from: d) == cal.component(.year, from: referenceDate) {
        dateFmt.dateFormat = "M月d日(EEE) HH:mm"
    } else {
        dateFmt.dateFormat = "yyyy年M月d日 HH:mm"
    }
    return dateFmt.string(from: d)
}

func signedYuan(_ v: Double) -> String {
    v < 0 ? "-\(yuan(-v))" : yuan(v)
}

func syncTimeText(_ ts: Double) -> String {
    guard ts > 0 else { return "尚未同步" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日 HH:mm"
    return f.string(from: Date(timeIntervalSince1970: ts))
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// Dismiss keyboard when tapping blank space inside a Form/List/ScrollView without intercepting
/// Buttons, Controls, TextFields, TextViews, DatePickers, SearchBars, or paste menus.
final class TapDismissView: UIView, UIGestureRecognizerDelegate {
    private weak var attachedView: UIView?
    private lazy var tap: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        g.cancelsTouchesInView = false
        g.delegate = self
        return g
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let old = attachedView {
            old.removeGestureRecognizer(tap)
            attachedView = nil
        }
        guard window != nil else { return }
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let vc = next as? UIViewController {
                vc.view.addGestureRecognizer(tap)
                attachedView = vc.view
                break
            }
            responder = next
        }
    }

    deinit {
        attachedView?.removeGestureRecognizer(tap)
    }

    @objc private func handleTap() {
        dismissKeyboard()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current: UIView? = touch.view
        while let v = current {
            if v is UITextField || v is UITextView || v is UIDatePicker || v is UISearchBar || v is UIControl {
                return false
            }
            current = v.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

struct KeyboardDismissOnTap: UIViewRepresentable {
    func makeUIView(context: Context) -> TapDismissView { TapDismissView() }
    func updateUIView(_ uiView: TapDismissView, context: Context) {}
}

// MARK: - Keyboard Visibility & Raised Center Tab Bar Metrics

@MainActor
final class KeyboardObserver: ObservableObject {
    static let shared = KeyboardObserver()

    @Published private(set) var isVisible: Bool = false

    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let showToken = center.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let height = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
            guard height > 60 else { return }
            MainActor.assumeIsolated {
                withAnimation(.easeOut(duration: 0.22)) {
                    self?.isVisible = true
                }
            }
        }
        let hideToken = center.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                withAnimation(.easeOut(duration: 0.22)) {
                    self?.isVisible = false
                }
            }
        }
        observers = [showToken, hideToken]
    }

    deinit {
        let center = NotificationCenter.default
        for token in observers {
            center.removeObserver(token)
        }
    }
}

// MARK: - Unified Toast Duration Policy, Controller & Dismiss Gestures

enum AppToastKind: Equatable, Sendable {
    case success
    case info
    case warning
    case error
    case progress

    var autoDismissNanoseconds: UInt64? {
        AppToastDurationPolicy.nanoseconds(for: self)
    }
}

enum AppToastDurationPolicy {
    static let successSeconds: TimeInterval = 3.0
    static let failureSeconds: TimeInterval = 5.0
    static let successNanoseconds: UInt64 = 3_000_000_000
    static let failureNanoseconds: UInt64 = 5_000_000_000

    static func duration(for kind: AppToastKind) -> TimeInterval? {
        switch kind {
        case .success, .info: return successSeconds
        case .warning, .error: return failureSeconds
        case .progress: return nil
        }
    }

    static func nanoseconds(for kind: AppToastKind) -> UInt64? {
        switch kind {
        case .success, .info: return successNanoseconds
        case .warning, .error: return failureNanoseconds
        case .progress: return nil
        }
    }

    static func duration(forDiaryTone tone: DiaryFeedbackTone) -> TimeInterval {
        switch tone {
        case .success, .info: return successSeconds
        case .warning, .error: return failureSeconds
        }
    }

    static func nanoseconds(forDiaryTone tone: DiaryFeedbackTone) -> UInt64 {
        switch tone {
        case .success, .info: return successNanoseconds
        case .warning, .error: return failureNanoseconds
        }
    }

    static func kind(ok: Bool) -> AppToastKind {
        ok ? .success : .error
    }
}

/// Controller-owned toast state with self-managed auto-dismiss timers.
/// Timers live on the controller instead of SwiftUI `.task(id:)` so navigation
/// transitions, sheet dismissals, or tab switches can never cancel dismissal
/// and leave a stale toast stuck on screen.
@MainActor
final class AppToastController: ObservableObject {
    @Published private(set) var message: String = ""
    @Published private(set) var kind: AppToastKind = .success
    @Published private(set) var tint: Color = .green
    @Published private(set) var toastID: UUID = UUID()

    private let sleepOperation: @Sendable (UInt64) async throws -> Void
    private var dismissTask: Task<Void, Never>?

    init(
        sleepOperation: @escaping @Sendable (UInt64) async throws -> Void = { ns in
            try await Task.sleep(nanoseconds: ns)
        }
    ) {
        self.sleepOperation = sleepOperation
    }

    deinit {
        dismissTask?.cancel()
    }

    func show(_ msg: String, ok: Bool) {
        show(msg, kind: AppToastDurationPolicy.kind(ok: ok), tint: ok ? .green : .red)
    }

    func show(_ msg: String, tone: AppToastKind) {
        show(msg, kind: tone)
    }

    func show(_ msg: String, kind: AppToastKind, tint: Color? = nil) {
        dismissTask?.cancel()
        dismissTask = nil

        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = ""
            return
        }

        let id = UUID()
        self.kind = kind
        self.tint = tint ?? Self.defaultTint(for: kind)
        self.message = trimmed
        self.toastID = id

        guard let delayNS = AppToastDurationPolicy.nanoseconds(for: kind) else {
            return
        }

        let sleep = self.sleepOperation
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await sleep(delayNS)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.toastID == id else { return }
            self.message = ""
            self.dismissTask = nil
        }
    }

    func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        message = ""
    }

    static func defaultTint(for kind: AppToastKind) -> Color {
        switch kind {
        case .success: return .green
        case .error: return .red
        case .warning: return .orange
        case .info, .progress: return AppGlassTheme.centerAccent
        }
    }
}

enum ToastSwipeDismissDirection {
    case up
    case down
}

extension View {
    func toastDismissGestures(
        direction: ToastSwipeDismissDirection = .down,
        onDismiss: @escaping () -> Void
    ) -> some View {
        self
            .onTapGesture(perform: onDismiss)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { value in
                        let dy = value.translation.height
                        let dx = value.translation.width
                        guard abs(dy) > abs(dx) else { return }
                        switch direction {
                        case .down:
                            if dy >= 24 { onDismiss() }
                        case .up:
                            if dy <= -24 { onDismiss() }
                        }
                    }
            )
    }
}
