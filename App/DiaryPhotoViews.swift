import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Helpers

func diaryShortTime(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.timeZone = DiaryCalendar.shanghaiTimeZone
    f.dateFormat = "HH:mm"
    return f.string(from: date)
}

func diaryDurationText(_ sec: TimeInterval) -> String {
    let total = max(0, Int(sec.rounded()))
    return String(format: "%02d:%02d", total / 60, total % 60)
}

func diaryDateTimeText(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.timeZone = DiaryCalendar.shanghaiTimeZone
    f.dateFormat = "M月d日 HH:mm"
    return f.string(from: date)
}

func diarySyncTimeLabel(_ ms: Int64) -> String {
    guard ms > 0 else { return "尚未同步" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.timeZone = DiaryCalendar.shanghaiTimeZone
    f.dateFormat = "M月d日 HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
}

func diaryFeedbackColor(_ tone: DiaryFeedbackTone) -> Color {
    switch tone {
    case .success: return .green
    case .info: return .accentColor
    case .warning: return .orange
    case .error: return .red
    }
}

func dismissDiaryKeyboard() {
    dismissKeyboard()
}

// MARK: - Diary Photo UI (Grid, Thumbnail, Fullscreen Viewer, Camera Picker)

struct DiaryPhotoViewerRequest: Identifiable {
    let id = UUID()
    let photos: [DiaryPhoto]
    let initialIndex: Int
}

/// Unified system camera wrapper (UIImagePickerController, sourceType = .camera).
/// Leaves `cameraDevice`, `cameraViewTransform`, and captured `info[.originalImage]` untouched
/// so front-camera preview mirroring and output orientation match the iOS system Camera app
/// with zero custom AVCapture preview and zero secondary flipping.
struct DiaryCameraPicker: UIViewControllerRepresentable {
    static let requiredSourceType: UIImagePickerController.SourceType = .camera
    static let allowsEditing = false
    static let appliesCustomMirroring = false
    static let usesCustomAVCapturePreview = false

    static var isCameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(requiredSourceType)
    }

    static func configure(
        _ picker: UIImagePickerController,
        delegate: (UIImagePickerControllerDelegate & UINavigationControllerDelegate)?
    ) {
        if isCameraAvailable {
            picker.sourceType = requiredSourceType
        }
        picker.allowsEditing = allowsEditing
        picker.delegate = delegate
    }

    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onDismiss: { dismiss() })
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        Self.configure(picker, delegate: context.coordinator)
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (UIImage) -> Void
        let onDismiss: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onDismiss: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onDismiss = onDismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let img = info[.originalImage] as? UIImage {
                onCapture(img)
            }
            onDismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onDismiss()
        }
    }
}

struct DiaryPhotoThumbnailView: View {
    let photo: DiaryPhoto
    let size: CGFloat
    var showUploadBadge: Bool = false
    var onTap: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil

    @EnvironmentObject private var diaryStore: DiaryStore
    @State private var localImage: UIImage?

    private var remoteFallbackURL: URL? {
        guard localImage == nil else { return nil }
        if diaryStore.ossConfig.isConfigured,
           let key = photo.ossKey, !key.isEmpty,
           let signed = DiaryOSSUploader.signedGetURL(for: key, config: diaryStore.ossConfig) {
            return signed
        }
        if let raw = photo.ossURL, !raw.isEmpty {
            return URL(string: raw)
        }
        return nil
    }

    private var taskKey: String {
        "\(photo.id.uuidString):\(photo.localFileName):\(photo.ossURL ?? "")"
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let localImage {
                    Image(uiImage: localImage)
                        .resizable()
                        .scaledToFill()
                } else if let url = remoteFallbackURL {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFill()
                        case .failure:
                            placeholderView(systemName: "photo.badge.exclamationmark")
                        default:
                            placeholderView(systemName: "photo")
                        }
                    }
                } else {
                    placeholderView(systemName: "photo")
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .onTapGesture {
                onTap?()
            }

            if showUploadBadge {
                uploadBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(4)
                    .allowsHitTesting(false)
            }

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 19))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.black.opacity(0.65))
                }
                .buttonStyle(.plain)
                .padding(3)
                .accessibilityLabel("移除这张照片")
            }
        }
        .frame(width: size, height: size)
        .task(id: taskKey) {
            guard !photo.localFileName.isEmpty else {
                localImage = nil
                return
            }
            let fileName = photo.localFileName
            let loaded = await Task.detached(priority: .utility) {
                DiaryPhotoStore.loadThumbnail(fileName: fileName, maxPixelSize: max(240, size * 2.5))
            }.value
            if !Task.isCancelled {
                localImage = loaded
            }
        }
    }

    private func placeholderView(systemName: String) -> some View {
        ZStack {
            Color.primary.opacity(0.06)
            Image(systemName: systemName)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var uploadBadge: some View {
        if photo.hasRemoteURL || photo.uploadState == .uploaded {
            Image(systemName: "checkmark.icloud.fill")
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(3)
                .background(Color.green.opacity(0.85), in: Circle())
                .accessibilityLabel("已备份到 OSS")
        } else if photo.uploadState == .uploading {
            ProgressView()
                .controlSize(.mini)
                .tint(.white)
                .padding(4)
                .background(Color.black.opacity(0.55), in: Circle())
                .accessibilityLabel("正在上传 OSS")
        } else if photo.uploadState == .failed {
            Image(systemName: "exclamationmark.icloud.fill")
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(3)
                .background(Color.red.opacity(0.88), in: Circle())
                .accessibilityLabel("OSS 上传失败，待重试")
        } else if diaryStore.ossConfig.isConfigured {
            Image(systemName: "icloud.and.arrow.up.fill")
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(3)
                .background(Color.orange.opacity(0.85), in: Circle())
                .accessibilityLabel("等待上传 OSS")
        }
    }
}

struct DiaryPhotoGridView: View {
    let photos: [DiaryPhoto]
    var showUploadBadge: Bool = false
    var onTapPhoto: ((Int) -> Void)? = nil
    var onRemovePhoto: ((DiaryPhoto) -> Void)? = nil

    private let spacing: CGFloat = 6

    var body: some View {
        if photos.count == 1, let first = photos.first {
            DiaryPhotoThumbnailView(
                photo: first,
                size: 168,
                showUploadBadge: showUploadBadge,
                onTap: { onTapPhoto?(0) },
                onRemove: onRemovePhoto.map { handler in { handler(first) } }
            )
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing), count: 3)
            LazyVGrid(columns: columns, spacing: spacing) {
                ForEach(Array(photos.enumerated()), id: \.element.id) { idx, photo in
                    GeometryReader { geo in
                        let side = max(44, geo.size.width)
                        DiaryPhotoThumbnailView(
                            photo: photo,
                            size: side,
                            showUploadBadge: showUploadBadge,
                            onTap: { onTapPhoto?(idx) },
                            onRemove: onRemovePhoto.map { handler in { handler(photo) } }
                        )
                    }
                    .aspectRatio(1, contentMode: .fit)
                }
            }
        }
    }
}

struct DiaryPhotoViewerSheet: View {
    let request: DiaryPhotoViewerRequest
    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int

    init(request: DiaryPhotoViewerRequest) {
        self.request = request
        let safeIdx = min(max(0, request.initialIndex), max(0, request.photos.count - 1))
        _currentIndex = State(initialValue: safeIdx)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(request.photos.enumerated()), id: \.element.id) { idx, photo in
                    DiaryZoomablePhotoPage(photo: photo)
                        .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: request.photos.count > 1 ? .automatic : .never))

            VStack {
                HStack {
                    if request.photos.count > 1 {
                        Text("\(currentIndex + 1) / \(request.photos.count)")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.5), in: Capsule())
                    }
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .accessibilityLabel("关闭大图")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if currentIndex >= 0 && currentIndex < request.photos.count {
                    let photo = request.photos[currentIndex]
                    VStack(spacing: 4) {
                        Text(diaryDateTimeText(photo.createdAt))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.88))
                        if let statusText = photoStatusCaption(photo) {
                            Text(statusText)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.bottom, 28)
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    private func photoStatusCaption(_ photo: DiaryPhoto) -> String? {
        if photo.hasRemoteURL {
            return "已备份至 OSS"
        }
        switch photo.uploadState {
        case .uploaded:
            return "已备份至 OSS"
        case .uploading:
            return "正在上传至 OSS…"
        case .pending:
            return "待上传至 OSS"
        case .failed:
            if let err = photo.lastUploadError, !err.isEmpty {
                return "OSS 上传失败（待重试）：\(err)"
            }
            return "OSS 上传失败，待重试"
        case .localOnly:
            return "仅保存在本机"
        }
    }
}

private struct DiaryZoomablePhotoPage: View {
    let photo: DiaryPhoto
    @EnvironmentObject private var diaryStore: DiaryStore
    @State private var localImage: UIImage?
    @State private var fullOSSImage: UIImage?
    @State private var isLoadingOSS = false
    @State private var ossLoadFailed = false
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    private var remoteURL: URL? {
        if diaryStore.ossConfig.isConfigured,
           let key = photo.ossKey, !key.isEmpty,
           let signed = DiaryOSSUploader.signedGetURL(for: key, config: diaryStore.ossConfig) {
            return signed
        }
        if let raw = photo.ossURL, !raw.isEmpty {
            return URL(string: raw)
        }
        return nil
    }

    private var displayImage: UIImage? {
        fullOSSImage ?? localImage
    }

    var body: some View {
        ZStack {
            if let img = displayImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(zoomGesture)
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            scale = scale > 1.2 ? 1.0 : 2.2
                            lastScale = scale
                        }
                    }

                if photo.isSlimmed && fullOSSImage == nil {
                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            if isLoadingOSS {
                                ProgressView().controlSize(.mini).tint(.white)
                                Text("正在加载 OSS 原图…")
                            } else if ossLoadFailed {
                                Image(systemName: "icloud.slash")
                                Text("原图加载失败，当前显示缩略图")
                            } else if !diaryStore.ossConfig.isConfigured {
                                Image(systemName: "photo")
                                Text("未配置 OSS，当前显示缩略图")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(.bottom, 86)
                    }
                    .allowsHitTesting(false)
                }
            } else if isLoadingOSS {
                ProgressView().tint(.white)
            } else if ossLoadFailed {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("图片加载失败")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.6))
                    Text("本地图片不存在")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: photo.id) {
            // 1) Load local file (full-res if unslimmed, or ~400px thumb placeholder if slimmed)
            if !photo.localFileName.isEmpty {
                let fileName = photo.localFileName
                let loaded = await Task.detached(priority: .userInitiated) {
                    DiaryPhotoStore.loadFullImage(fileName: fileName)
                }.value
                if !Task.isCancelled {
                    localImage = loaded
                }
            }
            // 2) If local is slimmed (or missing), check disk cache or download via signed OSS GET URL
            guard photo.isSlimmed || localImage == nil else { return }
            let ossKey = photo.ossKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !ossKey.isEmpty,
               let cached = await Task.detached(priority: .userInitiated, operation: {
                   DiaryPhotoStore.loadCachedOSSImage(for: ossKey)
               }).value {
                if !Task.isCancelled {
                    fullOSSImage = cached
                }
                return
            }
            guard let url = remoteURL else { return }
            isLoadingOSS = true
            ossLoadFailed = false
            defer { isLoadingOSS = false }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(status), let downloaded = UIImage(data: data) else {
                    ossLoadFailed = true
                    return
                }
                if !ossKey.isEmpty {
                    await Task.detached(priority: .utility) {
                        DiaryPhotoStore.saveCachedOSSImage(data: data, for: ossKey)
                    }.value
                }
                if !Task.isCancelled {
                    fullOSSImage = downloaded
                    diaryStore.refreshOSSCacheSize()
                }
            } catch {
                if !Task.isCancelled {
                    ossLoadFailed = true
                }
            }
        }
    }

    private var zoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let next = lastScale * value.magnification
                scale = min(max(next, 1.0), 4.0)
            }
            .onEnded { _ in
                if scale < 1.05 {
                    withAnimation(.easeOut(duration: 0.16)) { scale = 1.0 }
                    lastScale = 1.0
                } else {
                    lastScale = scale
                }
            }
    }
}
