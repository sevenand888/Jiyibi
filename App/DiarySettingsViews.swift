import SwiftUI
import UIKit
import PhotosUI
import AVFoundation

// MARK: - Settings Section ("日记与同步")

struct DiarySettingsSection: View {
    @EnvironmentObject var diaryStore: DiaryStore
    let showToast: (String, Bool) -> Void
    var includeReminderToggles: Bool = true
    var showOSSLink: Bool = false
    var onFocusField: ((String) -> Void)? = nil

    @State private var tokenText = ""
    @State private var exportZIPURL: URL?
    @State private var exportTXTURL: URL?
    @State private var reminderTime: Date = Date()
    private enum DiaryField: String, Hashable { case url, token }
    @FocusState private var focusedField: DiaryField?

    var body: some View {
        let stats = diaryStore.photoUploadStats
        Section("服务器与同步") {
            TextField("日记服务器地址", text: $diaryStore.serverURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focusedField, equals: .url)
                .id(DiaryField.url.rawValue)

            SecureField("日记服务器令牌", text: $tokenText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .token)
                .id(DiaryField.token.rawValue)

            Button("保存令牌到钥匙串") {
                let trimmed = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    showToast("日记令牌为空，未修改原钥匙串内容", false)
                    return
                }
                let ok = Keychain.set(trimmed, key: DiarySyncClient.tokenKeychainKey)
                    && Keychain.get(DiarySyncClient.tokenKeychainKey) == trimmed
                focusedField = nil
                dismissDiaryKeyboard()
                if ok {
                    tokenText = trimmed
                    showToast("日记令牌已保存到钥匙串 ✓", true)
                } else {
                    showToast("保存失败：钥匙串写入没成功", false)
                }
            }

            HStack {
                Button("测试连接") {
                    Task { await diaryStore.checkServerHealth() }
                }
                .appGlassButton()
                .controlSize(.small)

                Spacer()

                Button {
                    Task { await diaryStore.syncNow(silent: false) }
                } label: {
                    if diaryStore.isSyncing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Text("立即同步")
                    }
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)
                .disabled(diaryStore.isSyncing)
            }

            LabeledContent("上次同步", value: diarySyncTimeLabel(diaryStore.lastSyncAt))
            if diaryStore.unsyncedCount > 0 {
                LabeledContent("待上传", value: "\(diaryStore.unsyncedCount) 条")
            }
            if let h = diaryStore.lastHealth {
                LabeledContent("服务器") {
                    let keyText = (h.deepseekConfigured == true) ? "Key 已配" : "Key 未配"
                    Text("在线 · \(h.entriesCount ?? 0) 条 · \(keyText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !diaryStore.lastSyncMessage.isEmpty {
                LabeledContent("状态") {
                    Text(diaryStore.lastSyncMessage)
                        .font(.caption)
                        .foregroundStyle(diaryStore.lastSyncSuccess ? Color.secondary : Color.red)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .onAppear {
            tokenText = Keychain.get(DiarySyncClient.tokenKeychainKey)
            var comps = DateComponents()
            comps.hour = diaryStore.nightlyReminderHour
            comps.minute = diaryStore.nightlyReminderMinute
            reminderTime = Calendar.current.date(from: comps) ?? Date()
        }
        .onChange(of: focusedField) { _, field in
            if let field {
                onFocusField?(field.rawValue)
            }
        }

        Section("数据共享授权（按服务器独立）") {
            Toggle(isOn: Binding(
                get: { diaryStore.dataConsent.syncDailySpending },
                set: { newVal in
                    var next = diaryStore.dataConsent
                    next.syncDailySpending = newVal
                    diaryStore.updateDataConsent(next)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步每日收支汇总")
                    Text("仅含每日与分类合计，不含商户和备注")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { diaryStore.dataConsent.syncRecentTxs },
                set: { newVal in
                    var next = diaryStore.dataConsent
                    next.syncRecentTxs = newVal
                    diaryStore.updateDataConsent(next)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步近期交易明细")
                    Text("含商户、备注、金额、时间等明细")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { diaryStore.dataConsent.financeAskAllowOSS },
                set: { newVal in
                    var next = diaryStore.dataConsent
                    next.financeAskAllowOSS = newVal
                    diaryStore.updateDataConsent(next)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("问一问允许访问外部 OSS")
                    Text("默认关闭；需服务端同时允许并支持按用途隔离")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button("立即撤销当前服务器财务共享", role: .destructive) {
                diaryStore.revokeAllFinanceDataSharing()
                showToast("已撤销财务数据共享授权", true)
            }
        }

        Section("整理与导出") {
            Stepper("跨天切分：凌晨 \(diaryStore.dayRolloverHour):00", value: $diaryStore.dayRolloverHour, in: 0...6)

            if showOSSLink {
                NavigationLink(value: SettingsRoute.diaryOSS) {
                    HStack {
                        Text("照片 OSS 备份")
                        Spacer(minLength: 8)
                        Text(diaryStore.ossConfig.isConfigured ? "已启用" : "未配置")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }

            if stats.total > 0 {
                LabeledContent("本地照片") {
                    Text("\(stats.total) 张 · \(DiaryPhotoStore.formattedSize(diaryStore.localPhotoStorageBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button("导出 ZIP 归档") {
                do {
                    exportZIPURL = try diaryStore.exportArchiveZIP()
                    showToast("日记 ZIP 已生成 ✓", true)
                } catch {
                    showToast("导出失败：\(error.localizedDescription)", false)
                }
            }
            if let exportZIPURL {
                ShareLink(item: exportZIPURL) {
                    Label("分享 ZIP 归档", systemImage: "archivebox.fill")
                }
            }

            Button("导出纯文字 TXT") {
                do {
                    exportTXTURL = try diaryStore.exportPlainText()
                    showToast("纯文字 TXT 已生成 ✓", true)
                } catch {
                    showToast("TXT 导出失败：\(error.localizedDescription)", false)
                }
            }
            if let exportTXTURL {
                ShareLink(item: exportTXTURL) {
                    Label("分享纯文字 TXT", systemImage: "doc.plaintext.fill")
                }
            }
        }

        if includeReminderToggles {
            Section("提醒") {
                Toggle("每晚提醒记日记", isOn: $diaryStore.nightlyReminderEnabled)
                if diaryStore.nightlyReminderEnabled {
                    DatePicker("提醒时间", selection: $reminderTime, displayedComponents: .hourAndMinute)
                        .onChange(of: reminderTime) { _, newDate in
                            let comps = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                            diaryStore.nightlyReminderHour = comps.hour ?? 22
                            diaryStore.nightlyReminderMinute = comps.minute ?? 30
                        }
                }
                Toggle("周日 08:30 周分析提醒", isOn: $diaryStore.weeklyReminderEnabled)
            }
        }
    }
}

struct DiaryOSSSettingsSubpage: View {
    let showToast: (String, Bool) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                DiaryOSSSettingsSection(showToast: showToast) { fieldId in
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
        .navigationTitle("照片 OSS 备份")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Settings Section ("日记照片 OSS 备份")

struct DiaryOSSSettingsSection: View {
    @EnvironmentObject var diaryStore: DiaryStore
    let showToast: (String, Bool) -> Void
    var onFocusField: ((String) -> Void)? = nil

    @State private var endpointText = ""
    @State private var bucketText = ""
    @State private var prefixText = ""
    @State private var accessKeyIdText = ""
    @State private var accessKeySecretText = ""
    @State private var isTesting = false
    @State private var showClearConfirm = false
    private enum OSSField: String, Hashable { case endpoint, bucket, prefix, akId, akSecret }
    @FocusState private var focusedField: OSSField?

    private var canShowClearButton: Bool {
        let hasAnyText = !endpointText.isEmpty || !bucketText.isEmpty || !prefixText.isEmpty
            || !accessKeyIdText.isEmpty || !accessKeySecretText.isEmpty
        let differsFromDefaults = endpointText != DiaryOSSConfig.defaultEndpoint
            || bucketText != DiaryOSSConfig.defaultBucket
            || prefixText != DiaryOSSConfig.defaultPrefix
        return diaryStore.ossConfig.isConfigured
            || !accessKeyIdText.isEmpty
            || !accessKeySecretText.isEmpty
            || (hasAnyText && differsFromDefaults)
    }

    var body: some View {
        let stats = diaryStore.photoUploadStats
        Section("OSS 配置（密钥存钥匙串）") {
            LabeledContent("上传状态") {
                if diaryStore.ossConfig.isConfigured {
                    Text("已启用 · 已传 \(stats.uploaded) / 待传 \(stats.pending) / 失败 \(stats.failed)")
                        .font(.caption)
                        .foregroundStyle(stats.failed > 0 ? Color.orange : Color.green)
                } else {
                    Text("未配置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("本地照片占用") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(stats.total) 张 · \(DiaryPhotoStore.formattedSize(diaryStore.localPhotoStorageBytes))")
                        .font(.caption.monospacedDigit())
                    if stats.uploaded > 0 {
                        Text(stats.unslimmedUploaded == 0
                             ? "已瘦身（\(stats.slimmed)/\(stats.uploaded) 张留 ~400px 缩略图）"
                             : "已瘦身 \(stats.slimmed) / \(stats.uploaded) 张，\(stats.unslimmedUploaded) 张待瘦身")
                            .font(.caption2)
                            .foregroundStyle(stats.unslimmedUploaded == 0 ? Color.green : Color.orange)
                    } else if stats.total > 0 {
                        Text("未上传照片保留原图")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if stats.unslimmedUploaded > 0 {
                Button {
                    Task { await diaryStore.slimUploadedPhotosIfNeeded(manual: true) }
                } label: {
                    HStack {
                        Text("立即瘦身已上传照片")
                        Spacer()
                        if diaryStore.isSlimmingPhotos {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("\(stats.unslimmedUploaded) 张")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(diaryStore.isSlimmingPhotos)
            }

            if diaryStore.ossFullCacheBytes > 0 {
                Button {
                    diaryStore.clearOSSFullImageCache()
                } label: {
                    HStack {
                        Text("清空 OSS 大图缓存")
                        Spacer()
                        Text(DiaryPhotoStore.formattedSize(diaryStore.ossFullCacheBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            TextField("Endpoint（默认 \(DiaryOSSConfig.defaultEndpoint)）", text: $endpointText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focusedField, equals: .endpoint)
                .id(OSSField.endpoint.rawValue)

            TextField("Bucket（默认 \(DiaryOSSConfig.defaultBucket)）", text: $bucketText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .bucket)
                .id(OSSField.bucket.rawValue)

            TextField("Prefix 前缀（默认 \(DiaryOSSConfig.defaultPrefix)）", text: $prefixText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .prefix)
                .id(OSSField.prefix.rawValue)

            SecureField("AccessKeyId（存钥匙串）", text: $accessKeyIdText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .akId)
                .id(OSSField.akId.rawValue)

            SecureField("AccessKeySecret（存钥匙串）", text: $accessKeySecretText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .akSecret)
                .id(OSSField.akSecret.rawValue)

            HStack {
                Button("保存 OSS 配置") {
                    dismissDiaryKeyboard()
                    let ok = diaryStore.saveOSSConfig(
                        endpoint: endpointText,
                        bucket: bucketText,
                        prefix: prefixText,
                        accessKeyId: accessKeyIdText,
                        accessKeySecret: accessKeySecretText
                    )
                    if ok {
                        if diaryStore.ossConfig.isConfigured {
                            showToast("OSS 配置已保存，自动上传已开启 ✓", true)
                        } else {
                            showToast("已保存（信息未填全，自动上传保持关闭）", true)
                        }
                    } else {
                        showToast("保存失败：钥匙串写入未成功", false)
                    }
                }
                .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                .controlSize(.small)

                Spacer()

                Button {
                    dismissDiaryKeyboard()
                    isTesting = true
                    let cfg = diaryStore.ossConfig
                    Task {
                        defer { isTesting = false }
                        do {
                            let msg = try await DiaryOSSUploader.testConnection(config: cfg)
                            showToast(msg, true)
                        } catch {
                            showToast(error.localizedDescription, false)
                        }
                    }
                } label: {
                    if isTesting {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Text("测试连接")
                    }
                }
                .appGlassButton()
                .controlSize(.small)
                .disabled(!diaryStore.ossConfig.isConfigured || isTesting)
            }

            if diaryStore.ossConfig.isConfigured && (stats.pending > 0 || stats.failed > 0 || diaryStore.isUploadingPhotos) {
                Button {
                    Task { await diaryStore.processPhotoUploadQueue(manual: true) }
                } label: {
                    HStack {
                        Text(stats.failed > 0 ? "重试上传失败/待传照片" : "立即上传待传照片")
                        Spacer()
                        if diaryStore.isUploadingPhotos {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("\(stats.pending + stats.failed) 张")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(diaryStore.isUploadingPhotos)
            }

            if !diaryStore.lastPhotoUploadMessage.isEmpty {
                Text(diaryStore.lastPhotoUploadMessage)
                    .font(.caption)
                    .foregroundStyle(diaryStore.lastPhotoUploadSuccess ? Color.secondary : Color.red)
            }

            if canShowClearButton {
                Button("清空 OSS 配置与密钥", role: .destructive) {
                    showClearConfirm = true
                }
                .font(.footnote)
            }
        }
        .onAppear {
            let cfg = DiaryOSSConfig.loadCurrent()
            endpointText = cfg.endpoint
            bucketText = cfg.bucket
            prefixText = cfg.prefix
            accessKeyIdText = cfg.accessKeyId
            accessKeySecretText = cfg.accessKeySecret
        }
        .onChange(of: focusedField) { _, field in
            if let field {
                onFocusField?(field.rawValue)
            }
        }
        .confirmationDialog("清空 OSS 配置与钥匙串密钥？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空并关闭上传（保留本地照片）", role: .destructive) {
                dismissDiaryKeyboard()
                diaryStore.clearOSSConfig()
                endpointText = ""
                bucketText = ""
                prefixText = ""
                accessKeyIdText = ""
                accessKeySecretText = ""
                showToast("已清空 OSS 配置，自动上传已关闭", true)
            }
            Button("取消", role: .cancel) {}
        }
    }
}

// MARK: - On This Day Memories Card ("那年今日", Req 7b)

struct DiaryOnThisDayCard: View {
    let memories: [(year: Int, dayKey: String, digest: DiaryDailyDigest?, entries: [DiaryEntry])]
    let onJumpToDay: (String) -> Void

    var body: some View {
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("那年今日")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(memories.count) 段往年记忆")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            ForEach(memories, id: \.dayKey) { item in
                let snippet: String = {
                    if let d = item.digest?.text.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                        return d
                    }
                    let firstText = item.entries
                        .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    if let firstText { return firstText }
                    let photoCount = item.entries.reduce(0) { $0 + $1.photos.count }
                    return photoCount > 0 ? "（记录了 \(photoCount) 张照片）" : ""
                }()
                let yearsAgo = max(1, currentYear - item.year)
                let thumbPhoto = item.entries.flatMap(\.photos).first

                Button {
                    onJumpToDay(item.dayKey)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("\(String(item.year)) 年")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.orange)
                                Text("· \(yearsAgo) 年前")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            if !snippet.isEmpty {
                                Text(snippet)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        if let thumbPhoto {
                            DiaryPhotoThumbnailView(photo: thumbPhoto, size: 46)
                        }
                    }
                    .padding(10)
                    .appGlassSurface(cornerRadius: 12)
                }
                .buttonStyle(.plain)
            }
        }
        .appGlassCard(cornerRadius: 18, padding: 14, tint: .orange, borderTint: .orange, borderWidth: 0.9)
    }
}
