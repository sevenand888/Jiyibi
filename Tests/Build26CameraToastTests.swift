// Build 26 addendum : verify unified system camera contract,
// orientation normalization without double-flipping, and unified toast durations/timers.
import Foundation
import Testing
import UIKit
@testable import Bookkeeping

private actor ToastSleepGate {
    struct Waiter {
        let id: UUID
        let nanoseconds: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private var waiters: [Waiter] = []
    private(set) var recordedDurations: [UInt64] = []
    private(set) var cancelledDurations: [UInt64] = []

    func sleep(nanoseconds: UInt64) async throws {
        let id = UUID()
        recordedDurations.append(nanoseconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cancelledDurations.append(nanoseconds)
                    cont.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, nanoseconds: nanoseconds, continuation: cont))
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func cancel(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        cancelledDurations.append(removed.nanoseconds)
        removed.continuation.resume(throwing: CancellationError())
    }

    func resumeFirst() {
        guard !waiters.isEmpty else { return }
        let first = waiters.removeFirst()
        first.continuation.resume()
    }

    func waitForRecordedCount(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if recordedDurations.count >= count { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return false
    }

    func waitForPendingCount(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if waiters.count == count { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return false
    }

    func waitForCancelledCount(_ count: Int) async -> Bool {
        for _ in 0..<200 {
            if cancelledDurations.count >= count { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return false
    }
}

struct Build26CameraToastTests {
    // MARK: - Toast Duration Policy

    @Test func toastDurationPolicyMatchesSpec() {
        #expect(AppToastDurationPolicy.duration(for: .success) == 3.0)
        #expect(AppToastDurationPolicy.duration(for: .info) == 3.0)
        #expect(AppToastDurationPolicy.duration(for: .warning) == 5.0)
        #expect(AppToastDurationPolicy.duration(for: .error) == 5.0)
        #expect(AppToastDurationPolicy.duration(for: .progress) == nil)

        #expect(AppToastDurationPolicy.nanoseconds(for: .success) == 3_000_000_000)
        #expect(AppToastDurationPolicy.nanoseconds(for: .error) == 5_000_000_000)
        #expect(AppToastDurationPolicy.nanoseconds(for: .progress) == nil)

        #expect(AppToastDurationPolicy.duration(forDiaryTone: .success) == 3.0)
        #expect(AppToastDurationPolicy.duration(forDiaryTone: .info) == 3.0)
        #expect(AppToastDurationPolicy.duration(forDiaryTone: .warning) == 5.0)
        #expect(AppToastDurationPolicy.duration(forDiaryTone: .error) == 5.0)
    }

    // MARK: - AppToastController Timers & Cancellation

    @Test func successAndErrorAutoDismissWithCorrectDurations() async {
        let gate = ToastSleepGate()
        let controller = await MainActor.run {
            AppToastController(sleepOperation: { ns in try await gate.sleep(nanoseconds: ns) })
        }

        await MainActor.run { controller.show("已保存", ok: true) }
        #expect(await gate.waitForRecordedCount(1))
        #expect(await gate.recordedDurations == [3_000_000_000])
        #expect(await MainActor.run { controller.message } == "已保存")

        await gate.resumeFirst()
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(await MainActor.run { controller.message }.isEmpty)

        await MainActor.run { controller.show("保存失败", ok: false) }
        #expect(await gate.waitForRecordedCount(2))
        #expect(await gate.recordedDurations == [3_000_000_000, 5_000_000_000])
        #expect(await MainActor.run { controller.message } == "保存失败")

        await gate.resumeFirst()
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(await MainActor.run { controller.message }.isEmpty)
    }

    @Test func progressDoesNotAutoDismissUntilCompletedOrFailed() async {
        let gate = ToastSleepGate()
        let controller = await MainActor.run {
            AppToastController(sleepOperation: { ns in try await gate.sleep(nanoseconds: ns) })
        }

        await MainActor.run { controller.show("正在同步…", tone: .progress) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(await gate.recordedDurations.isEmpty)
        #expect(await MainActor.run { controller.message } == "正在同步…")

        // Transitioning from progress -> success starts a 3s timer.
        await MainActor.run { controller.show("同步完成", ok: true) }
        #expect(await gate.waitForRecordedCount(1))
        #expect(await gate.recordedDurations == [3_000_000_000])
        await gate.resumeFirst()
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(await MainActor.run { controller.message }.isEmpty)

        // Transitioning from progress -> error starts a 5s timer.
        await MainActor.run { controller.show("上传中…", tone: .progress) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(await gate.recordedDurations.count == 1)
        await MainActor.run { controller.show("上传失败", ok: false) }
        #expect(await gate.waitForRecordedCount(2))
        #expect(await gate.recordedDurations == [3_000_000_000, 5_000_000_000])
        await gate.resumeFirst()
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(await MainActor.run { controller.message }.isEmpty)
    }

    @Test func newToastCancelsOldTimerAndManualClearCancelsPendingTimer() async {
        let gate = ToastSleepGate()
        let controller = await MainActor.run {
            AppToastController(sleepOperation: { ns in try await gate.sleep(nanoseconds: ns) })
        }

        await MainActor.run { controller.show("第一条成功", ok: true) }
        #expect(await gate.waitForRecordedCount(1))
        #expect(await gate.waitForPendingCount(1))

        await MainActor.run { controller.show("第二条失败", ok: false) }
        #expect(await gate.waitForRecordedCount(2))
        #expect(await gate.waitForCancelledCount(1))
        #expect(await gate.cancelledDurations == [3_000_000_000])
        #expect(await gate.recordedDurations == [3_000_000_000, 5_000_000_000])
        #expect(await MainActor.run { controller.message } == "第二条失败")

        // Manual clear must cancel the second timer immediately.
        await MainActor.run { controller.clear() }
        #expect(await MainActor.run { controller.message }.isEmpty)
        #expect(await gate.waitForCancelledCount(2))
        #expect(await gate.cancelledDurations == [3_000_000_000, 5_000_000_000])
    }

    @Test func diaryStoreFeedbackUsesUnifiedDurationsAndCancelsReplacedTimer() async {
        let store = await MainActor.run { DiaryStore(db: DiaryDB.shared) }
        let storeGate = ToastSleepGate()
        await MainActor.run {
            store.feedbackSleepOperation = { ns in try await storeGate.sleep(nanoseconds: ns) }
            store.showFeedback("测试成功", tone: .success)
        }
        #expect(await storeGate.waitForRecordedCount(1))
        #expect(await storeGate.recordedDurations == [3_000_000_000])

        await MainActor.run {
            store.showFeedback("测试失败", tone: .error)
        }
        #expect(await storeGate.waitForRecordedCount(2))
        #expect(await storeGate.waitForCancelledCount(1))
        #expect(await storeGate.recordedDurations == [3_000_000_000, 5_000_000_000])
        #expect(await MainActor.run { store.feedback?.message } == "测试失败")

        await storeGate.resumeFirst()
        try? await Task.sleep(nanoseconds: 10_000_000)
        #expect(await MainActor.run { store.feedback == nil })

        await MainActor.run {
            store.showFeedback("测试警告", tone: .warning)
        }
        #expect(await storeGate.waitForRecordedCount(3))
        #expect(await storeGate.recordedDurations == [3_000_000_000, 5_000_000_000, 5_000_000_000])
        await MainActor.run { store.clearFeedback() }
        #expect(await MainActor.run { store.feedback == nil })
        #expect(await storeGate.waitForCancelledCount(2))
    }

    // MARK: - Unified System Camera & Orientation Contract

    @Test func diaryCameraPickerUsesSystemCameraWithoutCustomMirroring() async {
        #expect(DiaryCameraPicker.requiredSourceType == .camera)
        #expect(DiaryCameraPicker.allowsEditing == false)
        #expect(DiaryCameraPicker.appliesCustomMirroring == false)
        #expect(DiaryCameraPicker.usesCustomAVCapturePreview == false)

        await MainActor.run {
            let picker = UIImagePickerController()
            DiaryCameraPicker.configure(picker, delegate: nil)
            #expect(picker.allowsEditing == false)
            if DiaryCameraPicker.isCameraAvailable {
                #expect(picker.sourceType == .camera)
                #expect(picker.cameraViewTransform.isIdentity)
            }
        }
    }

    @Test func compressToJPEGPreservesLeftRightAndNormalizesMirroredOnce() throws {
        // Build a 40x20 bitmap: left half pure red, right half pure blue.
        let leftRightCG = makeTwoToneCGImage(width: 40, height: 20)

        // 1) `.up`: left must remain red, right must remain blue (no flip).
        let upImage = UIImage(cgImage: leftRightCG, scale: 1.0, orientation: .up)
        let upJPEG = try DiaryPhotoStore.compressToJPEG(image: upImage)
        let upDecoded = try #require(UIImage(data: upJPEG))
        #expect(upDecoded.imageOrientation == .up)
        let upLeft = try samplePixelRGB(in: upDecoded, xFraction: 0.2, yFraction: 0.5)
        let upRight = try samplePixelRGB(in: upDecoded, xFraction: 0.8, yFraction: 0.5)
        #expect(upLeft.r > 200 && upLeft.b < 60)
        #expect(upRight.b > 200 && upRight.r < 60)

        // 2) `.upMirrored`: UIKit normalizes mirror metadata exactly ONCE to `.up`
        // (left becomes blue, right becomes red — no double-flip back to red/blue).
        let mirroredImage = UIImage(cgImage: leftRightCG, scale: 1.0, orientation: .upMirrored)
        let mirroredJPEG = try DiaryPhotoStore.compressToJPEG(image: mirroredImage)
        let mirroredDecoded = try #require(UIImage(data: mirroredJPEG))
        #expect(mirroredDecoded.imageOrientation == .up)
        let mirroredLeft = try samplePixelRGB(in: mirroredDecoded, xFraction: 0.2, yFraction: 0.5)
        let mirroredRight = try samplePixelRGB(in: mirroredDecoded, xFraction: 0.8, yFraction: 0.5)
        #expect(mirroredLeft.b > 200 && mirroredLeft.r < 60)
        #expect(mirroredRight.r > 200 && mirroredRight.b < 60)

        // 3) `.right` (typical portrait sensor buffer 40x20 rotated 90° CW -> 20x40):
        // top half must be red, bottom half must be blue, orientation baked as `.up`.
        let rightImage = UIImage(cgImage: leftRightCG, scale: 1.0, orientation: .right)
        let rightJPEG = try DiaryPhotoStore.compressToJPEG(image: rightImage)
        let rightDecoded = try #require(UIImage(data: rightJPEG))
        #expect(rightDecoded.imageOrientation == .up)
        #expect(rightDecoded.size.height > rightDecoded.size.width)
        let rightTop = try samplePixelRGB(in: rightDecoded, xFraction: 0.5, yFraction: 0.2)
        let rightBottom = try samplePixelRGB(in: rightDecoded, xFraction: 0.5, yFraction: 0.8)
        #expect(rightTop.r > 200 && rightTop.b < 60)
        #expect(rightBottom.b > 200 && rightBottom.r < 60)
    }

    private func makeTwoToneCGImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        return ctx.makeImage()!
    }

    private func samplePixelRGB(
        in image: UIImage,
        xFraction: CGFloat,
        yFraction: CGFloat
    ) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let cg = try #require(image.cgImage)
        let w = cg.width
        let h = cg.height
        let bytesPerRow = w * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = min(max(0, Int(CGFloat(w) * xFraction)), w - 1)
        let py = min(max(0, Int(CGFloat(h) * yFraction)), h - 1)
        let offset = py * bytesPerRow + px * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
    }
}
