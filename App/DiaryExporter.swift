import Foundation
import CryptoKit
import ZIPFoundation

// MARK: - Plaintext ZIP & TXT Exporter (Markdown + YAML + Images, TXT, JSONL, Analysis Reports, manifest.json)

enum DiaryExporter {
    struct Manifest: Codable {
        var schemaVersion: Int
        var exportedAt: String
        var appVersion: String
        var entryCount: Int
        var dayCount: Int
        var digestCount: Int
        var photoCount: Int
        var reportCount: Int
        var files: [String: String]     // path -> "sha256:<hex>"
    }

    private struct RawJSONLDigest: Codable {
        var logicalDate: String
        var text: String
        var generatedAt: String?
        var sourceFragmentIds: [String]
        var sourceFingerprint: String
        var editedManually: Bool
        var updatedAt: String
        var revision: Int
    }

    private struct RawJSONLPhoto: Codable {
        var id: String
        var localFileName: String
        var createdAt: String
        var ossKey: String?
        var ossURL: String?
        var uploadState: String
    }

    private struct RawJSONLEntry: Codable {
        var id: String
        var dayKey: String
        var createdAt: String
        var updatedAt: String
        var source: String
        var text: String
        var rawText: String
        var mood: [String]
        var topics: [String]
        var people: [String]
        var linkedTxIds: [String]
        var photos: [RawJSONLPhoto]
        var revision: Int
    }

    private static func entrySourceLabel(_ entry: DiaryEntry) -> String {
        let hasText = !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasText && !entry.photos.isEmpty { return "照片" }
        return entry.source == .voice ? "语音" : "文字"
    }

    private static func photoReference(for photo: DiaryPhoto, hasLocalFile: Bool) -> String {
        if let ossURL = photo.ossURL?.trimmingCharacters(in: .whitespacesAndNewlines), !ossURL.isEmpty {
            return ossURL
        }
        let name = DiaryPhotoStore.sanitizedFileName(photo.localFileName)
        if !name.isEmpty {
            return hasLocalFile ? "images/\(name)" : name
        }
        if let ossKey = photo.ossKey?.trimmingCharacters(in: .whitespacesAndNewlines), !ossKey.isEmpty {
            return ossKey
        }
        return photo.id.uuidString.lowercased() + ".jpg"
    }

    static func exportZIP(
        entries: [DiaryEntry],
        digests: [DiaryDailyDigest] = [],
        reports: [DiaryAnalysisReport]
    ) throws -> URL {
        let activeEntries = entries.filter { !$0.isDeleted }
        let nonEmptyDigests = digests.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let digestByDay = Dictionary(uniqueKeysWithValues: nonEmptyDigests.map { ($0.logicalDate, $0) })

        let iso = ISO8601DateFormatter()
        iso.timeZone = DiaryCalendar.shanghaiTimeZone

        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "zh_CN")
        timeFmt.timeZone = DiaryCalendar.shanghaiTimeZone
        timeFmt.dateFormat = "HH:mm"

        var files: [(path: String, data: Data)] = []
        var checksums: [String: String] = [:]
        var includedImages = Set<String>()

        func appendFile(path: String, data: Data) {
            files.append((path: path, data: data))
            let digest = SHA256.hash(data: data)
            checksums[path] = "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
        }

        let groupedByDay = Dictionary(grouping: activeEntries, by: \.dayKey)
        let sortedDays = Array(Set(groupedByDay.keys).union(digestByDay.keys)).sorted()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]

        var allTxtBlocks: [String] = []

        for dayKey in sortedDays {
            let parts = dayKey.split(separator: "-")
            guard parts.count == 3 else { continue }
            let year = String(parts[0])
            let month = String(parts[1])
            let dayEntries = (groupedByDay[dayKey] ?? []).sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
            let dayDigest = digestByDay[dayKey]

            // 1) Markdown + YAML frontmatter (Upper: 原稿 with images | Lower: AI 整理 without repeated images)
            let allMoods = Array(Set(dayEntries.flatMap(\.mood))).sorted()
            let allTopics = Array(Set(dayEntries.flatMap(\.topics))).sorted()
            let allPeople = Array(Set(dayEntries.flatMap(\.people))).sorted()
            let allTxIds = Array(Set(dayEntries.flatMap { $0.linkedTxIds.map { $0.uuidString.lowercased() } })).sorted()
            let dayPhotoCount = dayEntries.reduce(0) { $0 + $1.photos.count }
            let digestGenLine = dayDigest?.generatedAt.map { "digest_generated_at: \(yamlString(iso.string(from: $0)))\n" } ?? ""

            var md = """
            ---
            day_key: \(yamlString(dayKey))
            entry_count: \(dayEntries.count)
            photo_count: \(dayPhotoCount)
            has_digest: \(dayDigest != nil ? "true" : "false")
            digest_edited_manually: \(dayDigest?.editedManually == true ? "true" : "false")
            \(digestGenLine)mood: \(yamlStringArray(allMoods))
            topics: \(yamlStringArray(allTopics))
            people: \(yamlStringArray(allPeople))
            linked_tx_ids: \(yamlStringArray(allTxIds))
            ---

            # \(dayKey)

            ## 原稿
            """

            var txt = "=== \(dayKey) ===\n\n【原稿】\n"

            if dayEntries.isEmpty {
                md += "\n\n（当天暂无原稿碎片）\n"
                txt += "\n（当天暂无原稿碎片）\n"
            } else {
                for item in dayEntries {
                    let srcLabel = entrySourceLabel(item)
                    let timeText = timeFmt.string(from: item.createdAt)
                    let bodyText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)

                    md += "\n\n### \(timeText) · \(srcLabel)\n\n"
                    txt += "\n[\(timeText) · \(srcLabel)]\n"

                    if !bodyText.isEmpty {
                        md += bodyText + "\n"
                        txt += bodyText + "\n"
                    }

                    if !item.photos.isEmpty {
                        var mdImgs: [String] = []
                        for photo in item.photos {
                            let cleanName = DiaryPhotoStore.sanitizedFileName(photo.localFileName)
                            var hasLocal = false
                            if !cleanName.isEmpty {
                                if includedImages.contains(cleanName) {
                                    hasLocal = true
                                } else if let imgData = DiaryPhotoStore.readData(fileName: cleanName), !imgData.isEmpty {
                                    includedImages.insert(cleanName)
                                    appendFile(path: "images/\(cleanName)", data: imgData)
                                    hasLocal = true
                                }
                            }
                            let ref = photoReference(for: photo, hasLocalFile: hasLocal)
                            mdImgs.append("![](\(ref))")
                            txt += "[图片: \(ref)]\n"
                        }
                        if !bodyText.isEmpty { md += "\n" }
                        md += mdImgs.joined(separator: "\n") + "\n"
                    }

                    let rawTrimmed = item.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawTrimmed.isEmpty && rawTrimmed != bodyText {
                        md += "\n> 原始识别：\(rawTrimmed.replacingOccurrences(of: "\n", with: " "))\n"
                        txt += "（原始识别：\(rawTrimmed.replacingOccurrences(of: "\n", with: " "))）\n"
                    }
                }
            }

            // Lower section: AI 整理 (never repeats image embeds; notes photo count at top)
            md += "\n---\n\n## AI 整理\n\n"
            txt += "\n--------------------\n【AI 整理】\n\n"
            if let dayDigest {
                let dBody = dayDigest.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if dayPhotoCount > 0 {
                    md += "> 共附 \(dayPhotoCount) 张照片（见上方原稿）\n"
                    txt += "（共附 \(dayPhotoCount) 张照片，见上方原稿）\n"
                }
                if dayDigest.editedManually {
                    md += "> （已手动编辑）\n"
                    txt += "（已手动编辑）\n"
                }
                if dayPhotoCount > 0 || dayDigest.editedManually {
                    md += "\n"
                }
                md += dBody + "\n"
                txt += dBody + "\n"
            } else {
                md += "（待整理）\n"
                txt += "（待整理）\n"
            }

            let mdPath = "entries/\(year)/\(month)/\(dayKey).md"
            appendFile(path: mdPath, data: Data(md.utf8))

            let txtPath = "txt/\(year)/\(month)/\(dayKey).txt"
            appendFile(path: txtPath, data: Data(txt.utf8))
            allTxtBlocks.append(txt)

            // 2) JSONL raw fragment records (when present)
            if !dayEntries.isEmpty {
                var jsonlLines: [String] = []
                for item in dayEntries {
                    let record = RawJSONLEntry(
                        id: item.id.uuidString.lowercased(),
                        dayKey: item.dayKey,
                        createdAt: iso.string(from: item.createdAt),
                        updatedAt: iso.string(from: item.updatedAt),
                        source: item.source.rawValue,
                        text: item.text,
                        rawText: item.rawText,
                        mood: item.mood,
                        topics: item.topics,
                        people: item.people,
                        linkedTxIds: item.linkedTxIds.map { $0.uuidString.lowercased() },
                        photos: item.photos.map {
                            RawJSONLPhoto(
                                id: $0.id.uuidString.lowercased(),
                                localFileName: DiaryPhotoStore.sanitizedFileName($0.localFileName),
                                createdAt: iso.string(from: $0.createdAt),
                                ossKey: $0.ossKey,
                                ossURL: $0.ossURL,
                                uploadState: $0.uploadState.rawValue
                            )
                        },
                        revision: item.revision
                    )
                    if let lineData = try? encoder.encode(record),
                       let line = String(data: lineData, encoding: .utf8) {
                        jsonlLines.append(line)
                    }
                }
                let jsonlPath = "raw/\(year)/\(month)/\(dayKey).jsonl"
                appendFile(path: jsonlPath, data: Data((jsonlLines.joined(separator: "\n") + "\n").utf8))
            }
        }

        if !allTxtBlocks.isEmpty {
            appendFile(path: "diary-all.txt", data: Data((allTxtBlocks.joined(separator: "\n\n") + "\n").utf8))
        }

        // 2b) Daily digests JSONL
        if !nonEmptyDigests.isEmpty {
            var digestLines: [String] = []
            for d in nonEmptyDigests.sorted(by: { $0.logicalDate < $1.logicalDate }) {
                let rec = RawJSONLDigest(
                    logicalDate: d.logicalDate,
                    text: d.text,
                    generatedAt: d.generatedAt.map { iso.string(from: $0) },
                    sourceFragmentIds: d.sourceFragmentIds.map { $0.uuidString.lowercased() },
                    sourceFingerprint: d.sourceFingerprint,
                    editedManually: d.editedManually,
                    updatedAt: iso.string(from: d.updatedAt),
                    revision: d.revision
                )
                if let lineData = try? encoder.encode(rec),
                   let line = String(data: lineData, encoding: .utf8) {
                    digestLines.append(line)
                }
            }
            if !digestLines.isEmpty {
                appendFile(path: "digests.jsonl", data: Data((digestLines.joined(separator: "\n") + "\n").utf8))
            }
        }

        // 3) Weekly analysis reports
        for report in reports.sorted(by: { $0.periodEnd < $1.periodEnd }) {
            let safeName = "\(report.periodStart)_\(report.periodEnd)"
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: "..", with: "-")
            let reportMD = """
            ---
            id: \(yamlString(report.id))
            period_start: \(yamlString(report.periodStart))
            period_end: \(yamlString(report.periodEnd))
            title: \(yamlString(report.title))
            created_at: \(yamlString(iso.string(from: report.createdAt)))
            ---

            # \(report.title)

            \(report.bodyMarkdown)
            """
            appendFile(path: "analysis/\(safeName).md", data: Data(reportMD.utf8))
        }

        // 4) manifest.json
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6.1"
        let manifest = Manifest(
            schemaVersion: 3,
            exportedAt: iso.string(from: Date()),
            appVersion: appVersion,
            entryCount: activeEntries.count,
            dayCount: sortedDays.count,
            digestCount: nonEmptyDigests.count,
            photoCount: includedImages.count,
            reportCount: reports.count,
            files: checksums
        )
        let manifestEncoder = JSONEncoder()
        manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifestData = try manifestEncoder.encode(manifest)
        files.append((path: "manifest.json", data: manifestData))

        let zipData = try DiaryZipArchive.build(files: files)
        let stampFmt = DateFormatter()
        stampFmt.locale = Locale(identifier: "en_US_POSIX")
        stampFmt.timeZone = DiaryCalendar.shanghaiTimeZone
        stampFmt.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "jiyibi-diary-\(stampFmt.string(from: Date())).zip"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try zipData.write(to: outURL, options: .atomic)
        return outURL
    }

    /// Standalone pure-text export: upper 原稿 (with image placeholders) + lower AI 整理 (photo count only).
    static func exportPlainText(
        entries: [DiaryEntry],
        digests: [DiaryDailyDigest] = []
    ) throws -> URL {
        let activeEntries = entries.filter { !$0.isDeleted }
        let nonEmptyDigests = digests.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let digestByDay = Dictionary(uniqueKeysWithValues: nonEmptyDigests.map { ($0.logicalDate, $0) })

        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "zh_CN")
        timeFmt.timeZone = DiaryCalendar.shanghaiTimeZone
        timeFmt.dateFormat = "HH:mm"

        let groupedByDay = Dictionary(grouping: activeEntries, by: \.dayKey)
        let sortedDays = Array(Set(groupedByDay.keys).union(digestByDay.keys)).sorted()

        var blocks: [String] = []
        for dayKey in sortedDays {
            let dayEntries = (groupedByDay[dayKey] ?? []).sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
            let dayDigest = digestByDay[dayKey]
            let dayPhotoCount = dayEntries.reduce(0) { $0 + $1.photos.count }

            var txt = "=== \(dayKey) ===\n\n【原稿】\n"
            if dayEntries.isEmpty {
                txt += "\n（当天暂无原稿碎片）\n"
            } else {
                for item in dayEntries {
                    let srcLabel = entrySourceLabel(item)
                    let timeText = timeFmt.string(from: item.createdAt)
                    let bodyText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    txt += "\n[\(timeText) · \(srcLabel)]\n"
                    if !bodyText.isEmpty {
                        txt += bodyText + "\n"
                    }
                    for photo in item.photos {
                        let hasLocal = !photo.localFileName.isEmpty && DiaryPhotoStore.fileExists(photo.localFileName)
                        let ref = photoReference(for: photo, hasLocalFile: hasLocal)
                        txt += "[图片: \(ref)]\n"
                    }
                    let rawTrimmed = item.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawTrimmed.isEmpty && rawTrimmed != bodyText {
                        txt += "（原始识别：\(rawTrimmed.replacingOccurrences(of: "\n", with: " "))）\n"
                    }
                }
            }

            txt += "\n--------------------\n【AI 整理】\n\n"
            if let dayDigest {
                if dayPhotoCount > 0 {
                    txt += "（共附 \(dayPhotoCount) 张照片，见上方原稿）\n"
                }
                if dayDigest.editedManually {
                    txt += "（已手动编辑）\n"
                }
                txt += dayDigest.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            } else {
                txt += "（待整理）\n"
            }
            blocks.append(txt)
        }

        let content = blocks.isEmpty ? "（暂无日记）\n" : (blocks.joined(separator: "\n\n") + "\n")
        let stampFmt = DateFormatter()
        stampFmt.locale = Locale(identifier: "en_US_POSIX")
        stampFmt.timeZone = DiaryCalendar.shanghaiTimeZone
        stampFmt.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "jiyibi-diary-\(stampFmt.string(from: Date())).txt"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try Data(content.utf8).write(to: outURL, options: .atomic)
        return outURL
    }

    static func yamlString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    static func yamlStringArray(_ items: [String]) -> String {
        "[" + items.map { yamlString($0) }.joined(separator: ", ") + "]"
    }
}

// MARK: - ZIP Archive Writer (ZIPFoundation, P1-2)

/// Builds the diary export archive in memory via ZIPFoundation.
/// Entry paths, contents and manifest checksums are unchanged from the
/// previous hand-rolled STORE writer; entries are now DEFLATE-compressed.
enum DiaryZipArchive {
    static func build(files: [(path: String, data: Data)], timestamp: Date = Date()) throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for file in files {
            let data = file.data
            try archive.addEntry(
                with: file.path,
                type: .file,
                uncompressedSize: Int64(data.count),
                modificationDate: timestamp,
                compressionMethod: .deflate
            ) { position, size in
                let start = Int(position)
                guard start < data.count else { return Data() }
                return data.subdata(in: start..<min(data.count, start + size))
            }
        }
        guard let zipData = archive.data else {
            throw CocoaError(.fileWriteUnknown)
        }
        return zipData
    }
}
