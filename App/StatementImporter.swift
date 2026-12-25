import Foundation
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation
import CoreXLSX

// MARK: - WeChat / Alipay Monthly Statement Importer (Req 1)

enum StatementPlatform: String, Codable {
    case wechat = "微信"
    case alipay = "支付宝"
    case unknown = "账单"
}

enum StatementImportError: LocalizedError {
    case emptyFile
    case unsupportedFormat(String)
    case encodingFailed
    case corruptXLSX(String)
    case headerNotFound
    case noValidRows(Int)

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "文件是空的，请选择微信支付或支付宝导出的账单文件。"
        case .unsupportedFormat(let ext):
            return "暂不支持 .\(ext) 格式，请上传微信支付/支付宝导出的 CSV、TXT 或 XLSX 文件。"
        case .encodingFailed:
            return "无法识别文件文本编码（已尝试 UTF-8、UTF-16 与 GBK/GB18030），请确认文件未损坏。"
        case .corruptXLSX(let reason):
            return "解析微信 XLSX 账单失败：\(reason)"
        case .headerNotFound:
            return "未找到账单表头行（需要包含「交易时间」与「金额 / 收/支」列）。请确认选择的是微信支付或支付宝官方导出的账单明细。"
        case .noValidRows(let skipped):
            return skipped > 0
                ? "未解析出可导入的收支记录（已跳过 \(skipped) 条不计收支/已关闭/退款记录）。"
                : "文件中没有可导入的收支记录。"
        }
    }
}

struct StatementRowCandidate: Identifiable, Equatable {
    let id = UUID()
    var date: Date
    var type: TxType
    var amountCents: Int
    var category: String
    var rawCategory: String
    var merchant: String
    var product: String
    var paymentMethod: String
    var status: String
    var platform: String
    var originalNote: String
    var isDuplicate: Bool
    var duplicateReason: String
    var isSelected: Bool

    var amountYuan: Double { Double(amountCents) / 100.0 }

    var mergedNote: String {
        [product, paymentMethod, originalNote]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "/" && $0 != "-" }
            .joined(separator: " · ")
    }

    func toTx() -> Tx {
        Tx(
            type: type,
            amountCents: amountCents,
            category: CategorySystem.normalize(category, type: type),
            note: mergedNote,
            merchant: merchant.trimmingCharacters(in: .whitespacesAndNewlines),
            platform: platform,
            date: date,
            source: "statement"
        )
    }
}

struct StatementParseSummary: Equatable {
    var platform: StatementPlatform
    var fileName: String
    var totalParsed: Int
    var duplicateCount: Int
    var newCount: Int
    var skippedCount: Int
    var rows: [StatementRowCandidate]
}

// MARK: - Parser Engine

enum StatementParser {
    static func parseFile(url: URL, existingTxs: [Tx]) throws -> StatementParseSummary {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        return try parseData(data, fileName: url.lastPathComponent, existingTxs: existingTxs)
    }

    static func parseData(_ data: Data, fileName: String, existingTxs: [Tx]) throws -> StatementParseSummary {
        guard !data.isEmpty else { throw StatementImportError.emptyFile }
        let ext = (fileName as NSString).pathExtension.lowercased()

        let table: [[String]]
        let head = Array(data.prefix(4))
        let isZipMagic = head.count >= 4 && head[0] == 0x50 && head[1] == 0x4B
        if ext == "xlsx" || isZipMagic {
            table = try StatementXLSXReader.readFirstSheetRows(from: data)
        } else if ext == "csv" || ext == "txt" || ext.isEmpty {
            let text = try decodeText(data)
            let delimiter: Character = detectDelimiter(in: text)
            table = parseDelimitedTable(text, delimiter: delimiter)
        } else {
            throw StatementImportError.unsupportedFormat(ext)
        }

        return try parseTable(table, fileName: fileName, existingTxs: existingTxs)
    }

    static func decodeText(_ data: Data) throws -> String {
        let head = Array(data.prefix(3))
        // UTF-8 BOM
        if head.count >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF {
            if let s = String(data: Data(data.dropFirst(3)), encoding: .utf8) { return s }
        }
        // UTF-16 LE / BE BOM
        if head.count >= 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)) {
            if let s = String(data: data, encoding: .utf16) { return s }
        }
        // Strict UTF-8
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        // GB18030 (superset of GBK / GB2312 — standard for Alipay CSV exports)
        let gbkCF = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let gbkEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gbkCF))
        if let s = String(data: data, encoding: gbkEnc) {
            return s
        }
        throw StatementImportError.encodingFailed
    }

    static func detectDelimiter(in text: String) -> Character {
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).prefix(60)
        for line in lines where line.contains("交易时间") {
            let commas = line.filter { $0 == "," }.count
            let tabs = line.filter { $0 == "\t" }.count
            if tabs > commas { return "\t" }
            return ","
        }
        return ","
    }

    /// RFC-4180 style CSV/TSV parser supporting quotes, escaped quotes, and multiline fields.
    static func parseDelimitedTable(_ input: String, delimiter: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(input)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    row.append(field.trimmingCharacters(in: .whitespacesAndNewlines))
                    field = ""
                } else if ch == "\r" || ch == "\n" {
                    row.append(field.trimmingCharacters(in: .whitespacesAndNewlines))
                    field = ""
                    if !(row.count == 1 && row[0].isEmpty) {
                        rows.append(row)
                    }
                    row = []
                    if ch == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 1
                    }
                } else {
                    field.append(ch)
                }
            }
            i += 1
        }
        row.append(field.trimmingCharacters(in: .whitespacesAndNewlines))
        if !(row.count == 1 && row[0].isEmpty) {
            rows.append(row)
        }
        return rows
    }

    static func parseTable(_ table: [[String]], fileName: String, existingTxs: [Tx]) throws -> StatementParseSummary {
        guard !table.isEmpty else { throw StatementImportError.emptyFile }

        // Detect platform hint from preamble lines (skipped automatically!)
        let preambleText = table.prefix(40).map { $0.joined(separator: " ") }.joined(separator: "\n")
        var platform: StatementPlatform = .unknown
        if preambleText.contains("支付宝") {
            platform = .alipay
        } else if preambleText.contains("微信支付") || preambleText.contains("微信昵称") || preambleText.contains("微信") {
            platform = .wechat
        }

        // Locate header row (skipping WeChat/Alipay instructions & metadata rows)
        var headerIndex: Int?
        var headers: [String] = []
        let scanLimit = min(table.count, 100)
        for i in 0..<scanLimit {
            let cleaned = table[i].map { cleanCell($0) }
            let hasTime = cleaned.contains { $0 == "交易时间" || $0.contains("交易时间") }
            let hasAmount = cleaned.contains { $0.contains("金额") }
            let hasIO = cleaned.contains { $0.contains("收/支") || $0.contains("收支") }
            if hasTime && (hasAmount || hasIO) {
                headerIndex = i
                headers = cleaned
                break
            }
        }
        guard let headerIdx = headerIndex else {
            throw StatementImportError.headerNotFound
        }

        if platform == .unknown {
            if headers.contains(where: { $0.contains("交易分类") || $0.contains("商品说明") || $0.contains("收/付款方式") }) {
                platform = .alipay
            } else if headers.contains(where: { $0.contains("金额(元)") || $0.contains("交易类型") }) {
                platform = .wechat
            }
        }

        func colIndex(_ candidates: [String]) -> Int? {
            for cand in candidates {
                if let exact = headers.firstIndex(where: { $0 == cand }) { return exact }
            }
            for cand in candidates {
                if let fuzzy = headers.firstIndex(where: { $0.contains(cand) }) { return fuzzy }
            }
            return nil
        }

        let timeCol = colIndex(["交易时间", "付款时间", "交易创建时间"])
        let ioCol = colIndex(["收/支", "收支", "收/支类型"])
        let amountCol = colIndex(["金额(元)", "金额", "交易金额(元)", "交易金额"])
        let merchantCol = colIndex(["交易对方", "对方名称", "商户名称"])
        let productCol = colIndex(["商品说明", "商品名称", "商品"])
        let rawCatCol = colIndex(["交易分类", "交易类型", "账单分类"])
        let methodCol = colIndex(["收/付款方式", "支付方式", "付款方式"])
        let statusCol = colIndex(["交易状态", "当前状态", "状态"])
        let noteCol = colIndex(["备注"])

        guard let timeIdx = timeCol, let amountIdx = amountCol else {
            throw StatementImportError.headerNotFound
        }

        func cell(_ r: [String], _ idx: Int?) -> String {
            guard let idx, idx >= 0, idx < r.count else { return "" }
            return cleanCell(r[idx])
        }

        var skippedCount = 0
        var rows: [StatementRowCandidate] = []
        let existingNorm = existingTxs.map { tx in
            (tx: tx, normMerchant: normalizeText(tx.merchant), normNote: normalizeText(tx.note))
        }

        for r in table.dropFirst(headerIdx + 1) {
            let joined = r.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if joined.isEmpty || joined.hasPrefix("---") { continue }

            let timeStr = cell(r, timeIdx)
            guard let date = parseDate(timeStr) else {
                // Footer note/summary line after statement body
                continue
            }

            let ioStr = cell(r, ioCol)
            let statusStr = cell(r, statusCol)
            let amountStr = cell(r, amountIdx)
            let merchant = cleanPlaceholder(cell(r, merchantCol))
            let product = cleanPlaceholder(cell(r, productCol))
            let rawCat = cleanPlaceholder(cell(r, rawCatCol))
            let paymentMethod = cleanPlaceholder(cell(r, methodCol))
            let note = cleanPlaceholder(cell(r, noteCol))

            // Skip non-cashflow/closed/fully-refunded entries
            if ioStr.contains("不计收支") || ioStr.contains("中性交易") {
                skippedCount += 1
                continue
            }
            if statusStr.contains("交易关闭") || statusStr.contains("已关闭") || statusStr.contains("已全额退款") {
                skippedCount += 1
                continue
            }

            guard let amountCents = parseAmountCents(amountStr), amountCents > 0 else {
                skippedCount += 1
                continue
            }

            let txType: TxType
            if ioStr.contains("收入") {
                txType = .income
            } else if ioStr.contains("支出") {
                txType = .expense
            } else if rawCat.contains("退款") || statusStr.contains("退款成功") {
                txType = .income
            } else if ioStr == "/" || ioStr.isEmpty {
                skippedCount += 1
                continue
            } else {
                txType = .expense
            }

            // Skip internal balance transfers marked "/" or explicit wallet recharge/withdraw if neutral
            if rawCat.contains("充值") || rawCat.contains("提现") {
                if ioStr != "支出" && ioStr != "收入" {
                    skippedCount += 1
                    continue
                }
            }

            let resolvedCat = CategoryResolver.resolve(
                merchant: merchant,
                product: "\(product) \(note)",
                note: "",
                platform: platform == .unknown ? "" : platform.rawValue,
                rawPlatformCategory: rawCat,
                type: txType,
                date: date,
                userRules: CategoryRuleStore.shared.activeRules
            )
            let guessedCat = resolvedCat.category

            // Duplicate check against existing ledger records (amount + time window + merchant similarity)
            let dupReason = detectDuplicate(
                date: date,
                type: txType,
                amountCents: amountCents,
                merchant: merchant,
                product: product,
                existing: existingNorm
            )
            let isDup = dupReason != nil

            rows.append(StatementRowCandidate(
                date: date,
                type: txType,
                amountCents: amountCents,
                category: guessedCat,
                rawCategory: rawCat,
                merchant: merchant,
                product: product,
                paymentMethod: paymentMethod,
                status: statusStr,
                platform: platform == .unknown ? "" : platform.rawValue,
                originalNote: note,
                isDuplicate: isDup,
                duplicateReason: dupReason ?? "",
                isSelected: !isDup
            ))
        }

        guard !rows.isEmpty else {
            throw StatementImportError.noValidRows(skippedCount)
        }

        rows.sort { $0.date > $1.date }
        let dupCount = rows.filter(\.isDuplicate).count
        return StatementParseSummary(
            platform: platform,
            fileName: fileName,
            totalParsed: rows.count,
            duplicateCount: dupCount,
            newCount: rows.count - dupCount,
            skippedCount: skippedCount,
            rows: rows
        )
    }

    // MARK: - Duplicate Detection

    static func detectDuplicate(
        date: Date,
        type: TxType,
        amountCents: Int,
        merchant: String,
        product: String,
        existing: [(tx: Tx, normMerchant: String, normNote: String)]
    ) -> String? {
        let normM = normalizeText(merchant)
        let normP = normalizeText(product)

        for item in existing {
            let tx = item.tx
            guard tx.type == type, tx.amountCents == amountCents else { continue }
            let delta = abs(tx.date.timeIntervalSince(date))

            let mSim = merchantSimilarity(lhs: normM, rhs: item.normMerchant)
            let crossSim = max(
                merchantSimilarity(lhs: normM, rhs: item.normNote),
                merchantSimilarity(lhs: normP, rhs: item.normMerchant),
                merchantSimilarity(lhs: normP, rhs: item.normNote)
            )
            let bestSim = max(mSim, crossSim)

            // Tight window (±15 min): exact timestamp/amount match even if merchant differs slightly or one side is blank
            if delta <= 900 {
                if bestSim >= 0.4 || normM.isEmpty || item.normMerchant.isEmpty {
                    let mins = Int((delta / 60.0).rounded())
                    return mins == 0 ? "金额与时间完全一致" : "金额相同且时间相差 \(mins) 分钟"
                }
            }
            // Same day / ±24h window with strong merchant similarity
            if delta <= 86_400 && bestSim >= 0.55 {
                return "同日同金额且商户相似"
            }
        }
        return nil
    }

    static func normalizeText(_ s: String) -> String {
        let lower = s.lowercased()
        let allowed = lower.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || (0x4E00...0x9FFF).contains(scalar.value)
        }
        return String(String.UnicodeScalarView(allowed))
    }

    /// Bigram Dice similarity (0.0 ... 1.0) with substring boost.
    static func merchantSimilarity(lhs: String, rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        if lhs == rhs { return 1.0 }
        if lhs.count >= 2 && rhs.count >= 2 && (lhs.contains(rhs) || rhs.contains(lhs)) {
            let ratio = Double(min(lhs.count, rhs.count)) / Double(max(lhs.count, rhs.count))
            return max(0.75, ratio)
        }
        let a = bigrams(lhs)
        let b = bigrams(rhs)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let overlap = a.intersection(b).count
        return Double(2 * overlap) / Double(a.count + b.count)
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = Array(s)
        guard chars.count >= 2 else { return [s] }
        var out = Set<String>()
        for i in 0..<(chars.count - 1) {
            out.insert(String(chars[i...i + 1]))
        }
        return out
    }

    // MARK: - Field Cleanup

    private static func cleanCell(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanPlaceholder(_ s: String) -> String {
        let t = cleanCell(s)
        return (t == "/" || t == "--" || t == "-") ? "" : t
    }

    static func parseAmountCents(_ raw: String) -> Int? {
        var s = raw
            .replacingOccurrences(of: "¥", with: "")
            .replacingOccurrences(of: "￥", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "，", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("+") || s.hasPrefix("-") {
            s.removeFirst()
        }
        guard let val = Double(s), val.isFinite, val > 0, val < 10_000_000 else { return nil }
        return Int((val * 100.0).rounded())
    }

    static func parseDate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 10 else { return nil }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let patterns = [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy/MM/dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy/MM/dd HH:mm",
            "yyyy-M-d H:mm:ss",
            "yyyy/M/d H:mm:ss",
            "yyyy-M-d H:mm",
            "yyyy/M/d H:mm",
            "yyyy-MM-dd",
            "yyyy/MM/dd"
        ]
        for p in patterns {
            fmt.dateFormat = p
            if let d = fmt.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - XLSX Reader (ZIPFoundation unpack + XML mapping, CoreXLSX shadow dual-run, P1-2)

enum StatementXLSXReader {
    private static let maxEntryBytes = 64 * 1024 * 1024

    /// Primary path stays the existing XML mapping (behavior unchanged);
    /// CoreXLSX runs as a shadow parser and only row/mismatch counts are
    /// logged (never cell content), so a real WeChat sample can prove
    /// equivalence before any promotion. See P1-2 in the optimizer state.
    static func readFirstSheetRows(from data: Data) throws -> [[String]] {
        let rows = try readFirstSheetRowsXML(from: data)
        shadowCompareCoreXLSX(data: data, legacyRows: rows)
        return rows
    }

    static func readFirstSheetRowsXML(from data: Data) throws -> [[String]] {
        let archive: Archive
        do {
            archive = try Archive(data: data, accessMode: .read)
        } catch {
            throw StatementImportError.corruptXLSX("压缩包无法打开")
        }
        let entryPaths = Set(archive.map(\.path))
        func loadEntry(_ name: String) throws -> Data? {
            guard let entry = archive[name] else { return nil }
            return try extractEntry(entry, from: archive)
        }

        // 1) Shared strings table (optional)
        var sharedStrings: [String] = []
        if let ssData = try loadEntry("xl/sharedStrings.xml") {
            let parser = SharedStringsXMLParser()
            sharedStrings = parser.parse(data: ssData)
        }

        // 2) Resolve first sheet XML path (fallback to xl/worksheets/sheet1.xml)
        let sheetPath: String = {
            if let wbData = try? loadEntry("xl/workbook.xml"),
               let relsData = try? loadEntry("xl/_rels/workbook.xml.rels"),
               let resolved = resolveFirstSheetPath(workbookData: wbData, relsData: relsData),
               entryPaths.contains(resolved) {
                return resolved
            }
            if entryPaths.contains("xl/worksheets/sheet1.xml") {
                return "xl/worksheets/sheet1.xml"
            }
            return entryPaths.first(where: { $0.hasPrefix("xl/worksheets/") && $0.hasSuffix(".xml") }) ?? ""
        }()

        guard !sheetPath.isEmpty, let sheetData = try loadEntry(sheetPath) else {
            throw StatementImportError.corruptXLSX("未找到工作表 XML")
        }

        let sheetParser = WorksheetXMLParser(sharedStrings: sharedStrings)
        return sheetParser.parse(data: sheetData)
    }

    /// ZIPFoundation extraction with the same 64 MiB per-entry cap the
    /// hand-rolled reader enforced (zip-bomb guard); entries are only
    /// read into memory by exact path, never written to disk (no Zip Slip).
    private static func extractEntry(_ entry: Entry, from archive: Archive) throws -> Data {
        guard entry.uncompressedSize <= Int64(maxEntryBytes) else {
            throw StatementImportError.corruptXLSX("条目长度异常：\(entry.path)")
        }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        do {
            _ = try archive.extract(entry) { chunk in
                guard data.count + chunk.count <= maxEntryBytes else {
                    throw StatementImportError.corruptXLSX("解压体积超出限制")
                }
                data.append(chunk)
            }
        } catch let error as StatementImportError {
            throw error
        } catch {
            throw StatementImportError.corruptXLSX("解压失败：\(entry.path)")
        }
        return data
    }

    // MARK: CoreXLSX shadow parser (P1-2 dual-run)

    static func readFirstSheetRowsCoreXLSX(from data: Data) throws -> [[String]] {
        let file = try XLSXFile(data: data)
        guard let path = try file.parseWorksheetPaths().first else {
            throw StatementImportError.corruptXLSX("未找到工作表 XML")
        }
        let worksheet = try file.parseWorksheet(at: path)
        let sharedStrings = try file.parseSharedStrings()

        var rows: [[String]] = []
        for row in worksheet.data?.rows ?? [] {
            var cells: [Int: String] = [:]
            var maxCol = -1
            for cell in row.cells {
                guard let col = columnIndex(fromLetters: cell.reference.column.value) else { continue }
                let value: String
                if cell.type == .sharedString, let sharedStrings,
                   let idx = cell.value.flatMap(Int.init),
                   idx >= 0, idx < sharedStrings.items.count {
                    let item = sharedStrings.items[idx]
                    value = item.text ?? item.richText.compactMap(\.text).joined()
                } else {
                    value = cell.inlineString?.text ?? cell.value ?? ""
                }
                cells[col] = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if col > maxCol { maxCol = col }
            }
            guard maxCol >= 0 else { continue }
            var arr = Array(repeating: "", count: maxCol + 1)
            for (col, val) in cells where col >= 0 && col < arr.count {
                arr[col] = val
            }
            if arr.contains(where: { !$0.isEmpty }) {
                rows.append(arr)
            }
        }
        return rows
    }

    private static func columnIndex(fromLetters letters: String) -> Int? {
        var value = 0
        var found = false
        for scalar in letters.uppercased().unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                found = true
                value = value * 26 + Int(scalar.value - 64)
            } else {
                break
            }
        }
        return found ? (value - 1) : nil
    }

    private static func shadowCompareCoreXLSX(data: Data, legacyRows: [[String]]) {
        do {
            let coreRows = try readFirstSheetRowsCoreXLSX(from: data)
            var mismatched = abs(legacyRows.count - coreRows.count)
            for i in 0..<min(legacyRows.count, coreRows.count) {
                let a = legacyRows[i]
                let b = coreRows[i]
                let width = max(a.count, b.count)
                for j in 0..<width {
                    let av = j < a.count ? a[j] : ""
                    let bv = j < b.count ? b[j] : ""
                    if av != bv {
                        mismatched += 1
                        break
                    }
                }
            }
            AppLog.importer.info(
                "xlsx dual-run legacyRows=\(legacyRows.count, privacy: .public) coreRows=\(coreRows.count, privacy: .public) mismatchedRows=\(mismatched, privacy: .public)"
            )
        } catch {
            AppLog.importer.error(
                "xlsx dual-run core failed domain=\(AppLog.domain(of: error), privacy: .public) code=\(AppLog.code(of: error), privacy: .public)"
            )
        }
    }

    // MARK: XML Helpers

    private static func resolveFirstSheetPath(workbookData: Data, relsData: Data) -> String? {
        class SheetRidParser: NSObject, XMLParserDelegate {
            var firstRid: String?
            func parser(_ parser: XMLParser, didStartElement elementName: String,
                        namespaceURI: String?, qualifiedName qName: String?,
                        attributes attributeDict: [String: String] = [:]) {
                if firstRid == nil && (elementName == "sheet" || elementName.hasSuffix(":sheet")) {
                    firstRid = attributeDict["r:id"] ?? attributeDict["id"]
                }
            }
        }
        class RelsParser: NSObject, XMLParserDelegate {
            let targetId: String
            var targetPath: String?
            init(targetId: String) { self.targetId = targetId }
            func parser(_ parser: XMLParser, didStartElement elementName: String,
                        namespaceURI: String?, qualifiedName qName: String?,
                        attributes attributeDict: [String: String] = [:]) {
                if elementName == "Relationship" || elementName.hasSuffix(":Relationship") {
                    if attributeDict["Id"] == targetId {
                        targetPath = attributeDict["Target"]
                    }
                }
            }
        }
        let p1 = SheetRidParser()
        let x1 = XMLParser(data: workbookData)
        x1.delegate = p1
        x1.parse()
        guard let rid = p1.firstRid else { return nil }

        let p2 = RelsParser(targetId: rid)
        let x2 = XMLParser(data: relsData)
        x2.delegate = p2
        x2.parse()
        guard var target = p2.targetPath else { return nil }
        if target.hasPrefix("/") { target.removeFirst() }
        if target.hasPrefix("xl/") { return target }
        return "xl/\(target)"
    }

    private final class SharedStringsXMLParser: NSObject, XMLParserDelegate {
        private var strings: [String] = []
        private var current = ""
        private var insideSI = false
        private var insideT = false

        func parse(data: Data) -> [String] {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
            return strings
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let name = localName(elementName)
            if name == "si" {
                insideSI = true
                current = ""
            } else if insideSI && name == "t" {
                insideT = true
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if insideSI && insideT {
                current += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(elementName)
            if name == "t" {
                insideT = false
            } else if name == "si" {
                strings.append(current)
                insideSI = false
            }
        }

        private func localName(_ s: String) -> String {
            s.split(separator: ":").last.map(String.init) ?? s
        }
    }

    private final class WorksheetXMLParser: NSObject, XMLParserDelegate {
        private let sharedStrings: [String]
        private var rows: [[String]] = []
        private var currentRow: [Int: String] = [:]
        private var maxColInRow = -1
        private var cellColIndex = 0
        private var cellType = ""
        private var captureValue = false
        private var buffer = ""
        private var nextAutoCol = 0

        init(sharedStrings: [String]) {
            self.sharedStrings = sharedStrings
        }

        func parse(data: Data) -> [[String]] {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
            return rows
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let name = localName(elementName)
            if name == "row" {
                currentRow = [:]
                maxColInRow = -1
                nextAutoCol = 0
            } else if name == "c" {
                cellType = attributeDict["t"] ?? ""
                if let ref = attributeDict["r"], let col = columnIndex(fromRef: ref) {
                    cellColIndex = col
                } else {
                    cellColIndex = nextAutoCol
                }
                nextAutoCol = cellColIndex + 1
                buffer = ""
            } else if name == "v" || name == "t" {
                captureValue = true
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if captureValue {
                buffer += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let name = localName(elementName)
            if name == "v" || name == "t" {
                captureValue = false
            } else if name == "c" {
                let resolved: String
                if cellType == "s", let idx = Int(buffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                   idx >= 0, idx < sharedStrings.count {
                    resolved = sharedStrings[idx]
                } else {
                    resolved = buffer
                }
                currentRow[cellColIndex] = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                if cellColIndex > maxColInRow { maxColInRow = cellColIndex }
            } else if name == "row" {
                if maxColInRow >= 0 {
                    var arr = Array(repeating: "", count: maxColInRow + 1)
                    for (col, val) in currentRow where col >= 0 && col < arr.count {
                        arr[col] = val
                    }
                    if arr.contains(where: { !$0.isEmpty }) {
                        rows.append(arr)
                    }
                }
            }
        }

        private func localName(_ s: String) -> String {
            s.split(separator: ":").last.map(String.init) ?? s
        }

        private func columnIndex(fromRef ref: String) -> Int? {
            var value = 0
            var found = false
            for scalar in ref.uppercased().unicodeScalars {
                if scalar.value >= 65 && scalar.value <= 90 {
                    found = true
                    value = value * 26 + Int(scalar.value - 64)
                } else {
                    break
                }
            }
            return found ? (value - 1) : nil
        }
    }
}

// MARK: - Statement Import UI

struct StatementImportView: View {
    @EnvironmentObject var store: LedgerStore
    @Environment(\.dismiss) private var dismiss

    @State private var showFilePicker = false
    @State private var summary: StatementParseSummary?
    @State private var errorMessage: String?
    @State private var isParsing = false
    @State private var isClassifyingAI = false
    @State private var infoBanner: String?
    @State private var saverPromptFeature: String? = nil

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.commaSeparatedText, .plainText, .tabSeparatedText]
        if let xlsx = UTType(filenameExtension: "xlsx") { types.append(xlsx) }
        if let csv = UTType(filenameExtension: "csv") { types.append(csv) }
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        types.append(.data)
        return types
    }

    var body: some View {
        List {
            Section {
                Button {
                    errorMessage = nil
                    infoBanner = nil
                    showFilePicker = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.badge.plus")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary == nil ? "选择微信/支付宝账单文件" : "重新选择账单文件")
                                .font(.subheadline.weight(.semibold))
                            Text("支持微信 XLSX / CSV、支付宝 CSV（自动识别 GBK 编码并跳过头部说明行）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isParsing { ProgressView() }
                    }
                    .padding(.vertical, 4)
                }
                .disabled(isParsing)
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            if let infoBanner {
                Section {
                    Label(infoBanner, systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }
            }

            if let sum = summary {
                let selectedCount = sum.rows.filter(\.isSelected).count
                let otherCount = sum.rows.filter { $0.isSelected && $0.category == "其他" }.count
                Section("解析预览 · \(sum.platform.rawValue)") {
                    LabeledContent("文件名", value: sum.fileName)
                    LabeledContent("解析总笔数", value: "\(sum.totalParsed) 笔")
                    LabeledContent("新增（默认选中）", value: "\(sum.newCount) 笔")
                    LabeledContent("疑似重复（默认不选）") {
                        Text("\(sum.duplicateCount) 笔")
                            .foregroundStyle(sum.duplicateCount > 0 ? Color.orange : Color.secondary)
                    }
                    if sum.skippedCount > 0 {
                        LabeledContent("已跳过（不计收支/已关闭等）", value: "\(sum.skippedCount) 条")
                    }
                    HStack {
                        Button("全选新增") {
                            for idx in summary!.rows.indices {
                                summary!.rows[idx].isSelected = !summary!.rows[idx].isDuplicate
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .appGlassButton()
                        .controlSize(.small)

                        Button("全不选") {
                            for idx in summary!.rows.indices {
                                summary!.rows[idx].isSelected = false
                            }
                        }
                        .font(.caption)
                        .appGlassButton()
                        .controlSize(.small)

                        Spacer()

                        if otherCount > 0 {
                            Button {
                                guard AIModeStore.current.allowsManualPureAI else {
                                    saverPromptFeature = "AI 补全账单分类"
                                    return
                                }
                                runAICategorize()
                            } label: {
                                if isClassifyingAI {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label("AI 补全分类(\(otherCount))", systemImage: "sparkles")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                            .controlSize(.small)
                            .disabled(isClassifyingAI || (AIModeStore.current.allowsManualPureAI && !AIParser.hasCurrentAPIKey))
                        }
                    }
                }

                Section("流水明细（点击勾选，灰底为疑似重复）") {
                    ForEach(sum.rows.indices, id: \.self) { idx in
                        let row = sum.rows[idx]
                        Button {
                            guard let cur = summary, idx < cur.rows.count else { return }
                            summary?.rows[idx].isSelected.toggle()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: row.isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(row.isSelected ? Color.accentColor : Color.secondary)

                                CategoryIconBadge(category: row.category, type: row.type, size: 32)
                                    .opacity(row.isDuplicate ? 0.5 : 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(!row.merchant.isEmpty ? row.merchant : (!row.product.isEmpty ? row.product : row.category))
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(row.isDuplicate ? Color.secondary : Color.primary)
                                            .lineLimit(1)
                                        if row.isDuplicate {
                                            Text("疑似重复")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text("\(row.category) · \(row.date.formatted(.dateTime.month().day().hour().minute()))\(row.product.isEmpty || row.product == row.merchant ? "" : " · " + row.product)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if row.isDuplicate && !row.duplicateReason.isEmpty {
                                        Text(row.duplicateReason)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }

                                Spacer()

                                Text((row.type == .expense ? "-" : "+") + yuan(row.amountYuan))
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(row.isDuplicate ? Color.secondary : (row.type == .income ? Color.green : Color.primary))
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .appGlassRowBackground(tint: row.isDuplicate ? .secondary : nil, opacity: row.isDuplicate ? 0.14 : 0)
                    }
                }

                Section {
                    Button {
                        confirmImport()
                    } label: {
                        HStack {
                            Spacer()
                            Label("确认导入 \(selectedCount) 笔并同步", systemImage: "square.and.arrow.down.on.square")
                                .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .appGlassProminentButton(tint: AppGlassTheme.centerAccent)
                    .disabled(selectedCount == 0)
                }
            }
        }
        .navigationTitle("导入账单对账")
        .navigationBarTitleDisplayMode(.inline)
        .appGlassListCanvas()
        .floatingTabBarScrollClearance()
        .aiSaverModeAlert(featureName: $saverPromptFeature)
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: allowedTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .failure(let err):
                errorMessage = "打开文件失败：\(err.localizedDescription)"
            case .success(let urls):
                guard let url = urls.first else { return }
                isParsing = true
                errorMessage = nil
                infoBanner = nil
                summary = nil
                let existing = store.txs
                Task {
                    do {
                        let parsed = try await Task.detached(priority: .userInitiated) {
                            try StatementParser.parseFile(url: url, existingTxs: existing)
                        }.value
                        await MainActor.run {
                            summary = parsed
                            isParsing = false
                        }
                    } catch {
                        await MainActor.run {
                            errorMessage = error.localizedDescription
                            isParsing = false
                        }
                    }
                }
            }
        }
    }

    private func runAICategorize() {
        guard let sum = summary else { return }
        let targets = sum.rows.enumerated().filter { $0.element.isSelected && $0.element.category == "其他" }
        guard !targets.isEmpty else { return }
        isClassifyingAI = true
        Task {
            let payload = targets.map { idx, r in
                (id: idx, type: r.type, merchant: r.merchant, text: "\(r.rawCategory) \(r.product) \(r.originalNote)")
            }
            let (mapping, warning) = await AIParser.classifyStatementRowsDetailed(payload)
            await MainActor.run {
                var updatedCount = 0
                for (idx, cat) in mapping {
                    if let cur = summary?.rows, idx >= 0, idx < cur.count {
                        let norm = CategorySystem.normalize(cat, type: cur[idx].type)
                        if norm != "其他" {
                            summary?.rows[idx].category = norm
                            updatedCount += 1
                        }
                    }
                }
                isClassifyingAI = false
                if let warning {
                    infoBanner = updatedCount > 0
                        ? "AI 已补全 \(updatedCount) 笔，部分失败：\(warning)"
                        : "\(warning)（已保留原分类）"
                } else {
                    infoBanner = updatedCount > 0 ? "AI 已补全 \(updatedCount) 笔分类" : "AI 未找到更合适的分类，已保留「其他」"
                }
            }
        }
    }

    private func confirmImport() {
        guard let sum = summary else { return }
        let chosen = sum.rows.filter(\.isSelected).map { $0.toTx() }
        guard !chosen.isEmpty else { return }
        do {
            let addedCount = try store.addBatchDurably(chosen)
            errorMessage = nil
            ServerSync.sync(store: store)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            infoBanner = "已导入 \(addedCount) 笔账单（来源：statement），正在后台同步服务器。"
            summary = nil
        } catch {
            infoBanner = nil
            errorMessage = store.canReadStorage
                ? "账本保存失败，已保留本次选择和编辑，请重试"
                : "账本读取失败，请先恢复原文件后重新打开 App；本次导入内容已保留"
        }
    }
}
