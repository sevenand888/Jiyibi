// P1-2 ZIPFoundation/CoreXLSX pilot (2026-12-22): synthetic WeChat-style
// XLSX built in-memory, legacy XML mapping vs CoreXLSX dual-run comparison,
// statement summary through the XLSX path, diary ZIP round-trip.
// Fictional data only; no real statement sample is bundled.
import Foundation
import Testing
import ZIPFoundation
@testable import Bookkeeping

struct StatementImportTests {
    /// Minimal OOXML package: shared strings + one worksheet, WeChat header
    /// layout, one expense row, one neutral row, one income row.
    private func syntheticWeChatXLSX() throws -> Data {
        let shared = [
            "微信支付账单明细",
            "交易时间", "交易类型", "交易对方", "商品", "收/支", "金额(元)", "支付方式", "当前状态", "备注",
            "2026-12-10 12:16:00", "商户消费", "示例面馆", "牛肉面套餐", "支出", "零钱", "支付成功", "/",
            "2026-12-12 18:00:00", "转账", "示例朋友", "不计收支", "已收款",
            "2026-12-15 15:00:00", "示例公司", "年度奖金", "收入", "余额宝", "已到账",
        ]
        let sharedXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="\(shared.count)" uniqueCount="\(shared.count)">\
        \(shared.map { "<si><t>\($0)</t></si>" }.joined())</sst>
        """
        func sCell(_ ref: String, _ idx: Int) -> String { "<c r=\"\(ref)\" t=\"s\"><v>\(idx)</v></c>" }
        func nCell(_ ref: String, _ value: String) -> String { "<c r=\"\(ref)\"><v>\(value)</v></c>" }
        // shared indices: 0 title; 1-9 headers; 10-17 row1; 18-22 row2; 23-28 row3
        let sheetXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>\
        <row r="1">\(sCell("A1", 0))</row>\
        <row r="2">\(sCell("A2", 1))\(sCell("B2", 2))\(sCell("C2", 3))\(sCell("D2", 4))\(sCell("E2", 5))\(sCell("F2", 6))\(sCell("G2", 7))\(sCell("H2", 8))\(sCell("I2", 9))</row>\
        <row r="3">\(sCell("A3", 10))\(sCell("B3", 11))\(sCell("C3", 12))\(sCell("D3", 13))\(sCell("E3", 14))\(nCell("F3", "25"))\(sCell("G3", 15))\(sCell("H3", 16))\(sCell("I3", 17))</row>\
        <row r="4">\(sCell("A4", 18))\(sCell("B4", 19))\(sCell("C4", 20))\(sCell("D4", 19))\(sCell("E4", 21))\(nCell("F4", "100"))\(sCell("G4", 15))\(sCell("H4", 22))\(sCell("I4", 17))</row>\
        <row r="5">\(sCell("A5", 23))\(sCell("B5", 19))\(sCell("C5", 24))\(sCell("D5", 25))\(sCell("E5", 26))\(nCell("F5", "2000"))\(sCell("G5", 27))\(sCell("H5", 28))\(sCell("I5", 17))</row>\
        </sheetData></worksheet>
        """
        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>
        """
        let relsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
        """
        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        <Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>
        """
        let rootRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
        """
        return try DiaryZipArchive.build(files: [
            (path: "[Content_Types].xml", data: Data(contentTypesXML.utf8)),
            (path: "_rels/.rels", data: Data(rootRelsXML.utf8)),
            (path: "xl/workbook.xml", data: Data(workbookXML.utf8)),
            (path: "xl/_rels/workbook.xml.rels", data: Data(relsXML.utf8)),
            (path: "xl/sharedStrings.xml", data: Data(sharedXML.utf8)),
            (path: "xl/worksheets/sheet1.xml", data: Data(sheetXML.utf8)),
        ])
    }

    private func padded(_ rows: [[String]]) -> [[String]] {
        let width = rows.map(\.count).max() ?? 0
        return rows.map { $0 + Array(repeating: "", count: width - $0.count) }
    }

    @Test func xlsxDualRunMatchesLegacyXML() throws {
        let data = try syntheticWeChatXLSX()
        let legacy = try StatementXLSXReader.readFirstSheetRowsXML(from: data)
        let core = try StatementXLSXReader.readFirstSheetRowsCoreXLSX(from: data)
        #expect(legacy.count == 5)
        #expect(padded(legacy) == padded(core))
        #expect(legacy[2][2] == "示例面馆")
        #expect(legacy[2][5] == "25")
    }

    @Test func xlsxStatementSummary() throws {
        let data = try syntheticWeChatXLSX()
        let summary = try StatementParser.parseData(data, fileName: "wechat_sample.xlsx", existingTxs: [])
        #expect(summary.platform == .wechat)
        #expect(summary.totalParsed == 2)
        #expect(summary.skippedCount == 1)
        #expect(summary.rows.contains { $0.merchant == "示例面馆" && $0.amountCents == 2500 && $0.type == .expense })
        #expect(summary.rows.contains { $0.merchant == "示例公司" && $0.amountCents == 200_000 && $0.type == .income })
    }

    @Test func corruptXLSXThrows() {
        #expect(throws: StatementImportError.self) {
            _ = try StatementParser.parseData(Data("PK\u{03}\u{04}not-a-zip".utf8), fileName: "bad.xlsx", existingTxs: [])
        }
    }

    @Test func diaryZipRoundTrip() throws {
        let files: [(path: String, data: Data)] = [
            (path: "manifest.json", data: Data("{\"schemaVersion\":3}".utf8)),
            (path: "2026/12/21.md", data: Data("# 日记\n示例内容".utf8)),
            (path: "images/示例照片.jpg", data: Data(repeating: 0xAB, count: 4096)),
            (path: "empty.txt", data: Data()),
        ]
        let zipData = try DiaryZipArchive.build(files: files)
        let archive = try Archive(data: zipData, accessMode: .read)
        #expect(Set(archive.map(\.path)) == Set(files.map(\.path)))
        for file in files {
            let entry = try #require(archive[file.path])
            var extracted = Data()
            _ = try archive.extract(entry) { extracted.append($0) }
            #expect(extracted == file.data)
        }
    }
    @MainActor @Test func shortcutPersistenceFailureSkipsCompletionAndAllowsRetry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quick-record-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        var shouldFail = true
        let store = LedgerStore(storageURL: url, writer: { data, destination in
            if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        })
        let tx = Tx(type: .expense, amountCents: 1200, category: "餐饮", note: "测试午餐", merchant: "", platform: "", date: Date(timeIntervalSince1970: 1_766_000_000), source: "shortcut")
        var completionCount = 0
        let failed = QuickRecordIntent.record(tx, store: store) { _ in completionCount += 1 }
        #expect(failed == .persistenceFailed)
        #expect(store.txs.isEmpty)
        #expect(completionCount == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        shouldFail = false
        let saved = QuickRecordIntent.record(tx, store: store) { saved in
            // Completion observes the durable record used by notifications and synchronization.
            let persisted = try? JSONDecoder().decode([Tx].self, from: Data(contentsOf: url))
            #expect(persisted?.contains(where: { $0.id == saved.id }) == true)
            completionCount += 1
        }
        #expect(saved == .added)
        #expect(completionCount == 1)
        let repeated = QuickRecordIntent.record(tx, store: store) { _ in completionCount += 1 }
        #expect(repeated == .duplicateSameId)
        #expect(completionCount == 1)
        #expect(store.txs.count == 1)
    }

}
