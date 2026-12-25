// Migrated from Tests/v055_main.swift to Swift Testing (P0-1, 2026-12-22).
// Assertions preserved verbatim; failure counter asserted at the end.
import Foundation
import Testing
@testable import Bookkeeping

struct V055Tests {
    @Test func v055Features() {
        // Synthetic self-test suite for v0.5.5 (build 12) features.
        // Contains ONLY fictional data (zero personal information).
        // Compile on macOS (iOS Simulator SDK / XCTest or SwiftUI module context) alongside App sources.

        var failures = 0

        func expect(_ cond: @autoclosure () -> Bool, _ name: String) {
            if cond() {
                print("PASS \(name)")
            } else {
                print("FAIL \(name)")
                failures += 1
            }
        }

        func makeDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }

        // 1) Category normalization (subcategories -> canonical 18 expense + 5 income)
        expect(CategorySystem.normalize("午餐", type: .expense) == "餐饮·午餐", "午餐 -> 餐饮·午餐")
        expect(CategorySystem.normalize("外卖", type: .expense) == "餐饮", "外卖 -> 餐饮")
        expect(CategorySystem.normalize("地铁", type: .expense) == "交通·地铁", "地铁 -> 交通·地铁")
        expect(CategorySystem.normalize("猫粮", type: .expense) == "宠物", "猫粮 -> 宠物")
        expect(CategorySystem.normalize("理发", type: .expense) == "日常·理发", "理发 -> 日常·理发")
        expect(CategorySystem.normalize("衣服", type: .expense) == "购物·服饰", "衣服 -> 购物·服饰")
        expect(CategorySystem.normalize("健身", type: .expense) == "运动", "健身 -> 运动")
        expect(CategorySystem.normalize("酒店", type: .expense) == "旅行", "酒店 -> 旅行")
        expect(CategorySystem.normalize("随礼", type: .expense) == "人情", "随礼 -> 人情")
        expect(CategorySystem.normalize("耳机", type: .expense) == "购物·数码", "耳机 -> 购物·数码")
        expect(CategorySystem.normalize("订阅", type: .expense) == "软件", "订阅 -> 软件")
        expect(CategorySystem.normalize("年终奖", type: .income) == "奖金", "年终奖 -> 奖金")
        expect(CategorySystem.normalize("其他收入", type: .income) == "其他", "其他收入 -> 其他")
        expect(CategorySystem.defaultExpenseNames.count == 30, "30 canonical expense categories")
        expect(CategorySystem.defaultIncomeNames.count == 5, "5 canonical income categories")

        // 2) Statement import parsing & dedupe (WeChat UTF-8 CSV + Alipay GBK CSV + error handling)
        let existingTx = Tx(
            type: .expense,
            amountCents: 2500,
            category: "餐饮",
            note: "牛肉面",
            merchant: "示例面馆",
            platform: "微信",
            date: makeDate(2026, 12, 10, 12, 15),
            source: "screenshot"
        )

        let sampleWeChatCSV = """
        微信支付账单明细
        微信昵称：[示例用户]
        起始时间：[2026-12-01 00:00:00] 终止时间：[2026-12-31 23:59:59]
        ----------------------微信支付账单明细列表--------------------
        交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
        2026-12-10 12:16:00,商户消费,示例面馆(A店),牛肉面套餐,支出,¥25.00,零钱,支付成功,10001,20001,/
        2026-12-11 08:30:00,商户消费,地铁出行,地铁乘车,支出,¥4.00,零钱,支付成功,10002,20002,/
        2026-12-12 18:00:00,转账,示例朋友,转账,不计收支,¥100.00,零钱,已收款,10003,20003,/
        2026-12-13 09:00:00,商户消费,示例书店,取消订单,支出,¥39.00,零钱,已全额退款,10004,20004,/
        """

        do {
            let parsed = try StatementParser.parseData(Data(sampleWeChatCSV.utf8), fileName: "wechat_sample.csv", existingTxs: [existingTx])
            expect(parsed.platform == .wechat, "WeChat platform detected")
            expect(parsed.totalParsed == 2, "WeChat parsed 2 valid rows (skipped neutral & refunded)")
            expect(parsed.duplicateCount == 1, "WeChat detected 1 duplicate")
            expect(parsed.newCount == 1, "WeChat detected 1 new row")
            let dupRow = parsed.rows.first(where: { $0.isDuplicate })
            let newRow = parsed.rows.first(where: { !$0.isDuplicate })
            expect(dupRow?.isSelected == false, "Duplicate defaults to unchecked")
            expect(newRow?.isSelected == true, "New row defaults to checked")
            expect(newRow?.category == "交通·地铁", "WeChat metro row categorized as 交通·地铁")
        } catch {
            expect(false, "WeChat CSV parse threw unexpectedly: \(error)")
        }

        // Alipay GBK CSV
        let sampleAlipayText = """
        支付宝交易记录明细查询
        账号:[example@example.com]
        ------------------------------------------------------------------------------------
        交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
        2026-12-14 10:00:00,餐饮美食,示例咖啡店,demo@pay,拿铁咖啡,支出,18.50,花呗,交易成功,A001,M001,
        2026-12-15 15:00:00,收入,示例公司,corp@pay,年度奖金,收入,2000.00,余额宝,交易成功,A002,M002,
        """
        let gbkEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbkData = sampleAlipayText.data(using: gbkEncoding) {
            do {
                let parsed = try StatementParser.parseData(gbkData, fileName: "alipay_sample.csv", existingTxs: [])
                expect(parsed.platform == .alipay, "Alipay GBK platform detected")
                expect(parsed.totalParsed == 2, "Alipay GBK parsed 2 rows")
                expect(parsed.rows.contains(where: { $0.category == "餐饮" && $0.amountCents == 1850 }), "Alipay coffee -> 餐饮 18.50")
                expect(parsed.rows.contains(where: { $0.type == .income && $0.category == "奖金" }), "Alipay bonus -> 收入/奖金")
            } catch {
                expect(false, "Alipay GBK parse threw unexpectedly: \(error)")
            }
        } else {
            expect(false, "Could not encode synthetic Alipay GBK data")
        }

        // Bad file throws explicit error
        do {
            _ = try StatementParser.parseData(Data("hello,world\n1,2".utf8), fileName: "bad.csv", existingTxs: [])
            expect(false, "Bad CSV should fail with headerNotFound")
        } catch StatementImportError.headerNotFound {
            expect(true, "Bad CSV throws headerNotFound cleanly")
        } catch {
            expect(false, "Bad CSV threw wrong error: \(error)")
        }

        // 3) Chat correction intent detection & phrasing stripping
        let prevBill = ParsedBill(amountCents: 1800, merchant: "食堂", platform: "", category: "餐饮", type: .expense, date: Date(), paymentMethod: "", product: "午饭")
        if let i1 = ChatCorrection.detect("应该记录猪肝面", hasPreviousContext: true) {
            let r1 = ChatCorrection.apply(intent: i1, to: prevBill)
            expect(!r1.bill.product.contains("应该记录") && !r1.bill.merchant.contains("应该记录"), "No 应该记录 leaked into fields")
            expect(r1.bill.merchant == "猪肝面" || r1.bill.product == "猪肝面", "Extracted 猪肝面")
        } else {
            expect(false, "Failed to detect 应该记录猪肝面")
        }
        if let i2 = ChatCorrection.detect("不是食堂是沙县小吃", hasPreviousContext: true) {
            let r2 = ChatCorrection.apply(intent: i2, to: prevBill)
            expect(r2.bill.merchant == "沙县小吃", "不是X是Y replaced merchant cleanly")
        } else {
            expect(false, "Failed to detect 不是食堂是沙县小吃")
        }
        if let i3 = ChatCorrection.detect("记错了，改成 9.9 元", hasPreviousContext: true) {
            let r3 = ChatCorrection.apply(intent: i3, to: prevBill)
            expect(r3.bill.amountCents == 990, "Amount corrected to 9.90")
            expect(!r3.bill.product.contains("记错了") && !r3.bill.product.contains("改成"), "No correction phrasing leaked")
        } else {
            expect(false, "Failed to detect 记错了，改成 9.9 元")
        }
        if let i4 = ChatCorrection.detect("备注改成和朋友聚餐", hasPreviousContext: true) {
            let r4 = ChatCorrection.apply(intent: i4, to: prevBill)
            expect(r4.bill.product == "和朋友聚餐", "Note updated without prefix")
        } else {
            expect(false, "Failed to detect 备注改成和朋友聚餐")
        }
        if let i5 = ChatCorrection.detect("把类型改成收入", hasPreviousContext: true) {
            expect(i5.field == .type, "把类型改成收入 maps to .type")
            let r5 = ChatCorrection.apply(intent: i5, to: prevBill)
            expect(r5.bill.type == .income && r5.bill.category == "其他", "Type updated to income and expense category re-normalized")
            expect(r5.bill.merchant == "食堂" && r5.bill.product == "午饭", "Merchant/product preserved on type correction")
        } else {
            expect(false, "Failed to detect 把类型改成收入")
        }
        if let i6 = ChatCorrection.detect("不是支出是收入", hasPreviousContext: true) {
            expect(i6.field == .type, "不是支出是收入 maps to .type")
            let r6 = ChatCorrection.apply(intent: i6, to: prevBill)
            expect(r6.bill.type == .income && r6.bill.category == "其他" && r6.bill.merchant == "食堂", "Type correction does not overwrite merchant")
        } else {
            expect(false, "Failed to detect 不是支出是收入")
        }
        if let i7 = ChatCorrection.detect("类型改成收入，工资", hasPreviousContext: true) {
            expect(i7.field == .type, "类型改成收入，工资 maps to .type")
            let r7 = ChatCorrection.apply(intent: i7, to: prevBill)
            expect(r7.bill.type == .income && r7.bill.category == "工资", "Type and income category updated together")
        } else {
            expect(false, "Failed to detect 类型改成收入，工资")
        }
        let prevIncome = TxType.income
        let prevIncomeBill = ParsedBill(amountCents: 500000, merchant: "示例公司", platform: "", category: "工资", type: prevIncome, date: Date(), paymentMethod: "", product: "打车")
        if let i8 = ChatCorrection.detect("改成支出", hasPreviousContext: true) {
            expect(i8.field == .type, "改成支出 maps to .type")
            let r8 = ChatCorrection.apply(intent: i8, to: prevIncomeBill)
            expect(r8.bill.type == .expense && r8.bill.category == "交通", "Switching income->expense re-normalizes category from merchant/product")
        } else {
            expect(false, "Failed to detect 改成支出")
        }
        expect(ChatCorrection.detect("午饭 25", hasPreviousContext: true) == nil, "Normal sentence is not treated as correction")

        // 4) Recurring fixed expenses (daily / weekly / monthly month-end clamping / anti-duplication)
        let cal = RecurringEngine.shanghaiCalendar()
        let dailyRule = RecurringRule(name: "通勤", amountCents: 1000, category: "交通", frequency: .daily, startDate: makeDate(2026, 12, 18))
        let dueDaily = RecurringEngine.dueOccurrences(for: dailyRule, now: makeDate(2026, 12, 21), calendar: cal)
        expect(dueDaily.count == 4, "Daily catch-up generates 4 missed days (18-21)")

        var dailyOnce = dailyRule
        dailyOnce.generatedPeriods = dueDaily.map(\.periodKey)
        expect(RecurringEngine.dueOccurrences(for: dailyOnce, now: makeDate(2026, 12, 21), calendar: cal).isEmpty, "Same period never regenerates")

        let febRule = RecurringRule(name: "房租", amountCents: 300000, category: "居住", frequency: .monthly, dayOfMonth: 31, startDate: makeDate(2026, 2, 1))
        let febDue = RecurringEngine.dueOccurrences(for: febRule, now: makeDate(2026, 2, 28), calendar: cal)
        expect(febDue.count == 1 && febDue[0].periodKey == "2026-02", "Monthly day 31 clamps cleanly to Feb 28")

        // 5) Quick templates auto-candidates
        let txsForTpl = [
            Tx(type: .expense, amountCents: 990, category: "餐饮", note: "", merchant: "示例面馆", platform: "", date: makeDate(2026, 12, 19), source: "manual"),
            Tx(type: .expense, amountCents: 990, category: "餐饮", note: "", merchant: "示例面馆", platform: "", date: makeDate(2026, 12, 20), source: "manual"),
            Tx(type: .expense, amountCents: 1800, category: "餐饮", note: "", merchant: "单次消费店", platform: "", date: makeDate(2026, 12, 20), source: "manual")
        ]
        let candidates = TemplatesStore.autoCandidates(from: txsForTpl, existing: [], now: makeDate(2026, 12, 21))
        expect(candidates.count == 1 && candidates[0].name == "示例面馆", "Auto-candidate picks repeated >=2 merchant")
        #expect(failures == 0)
    }
}
