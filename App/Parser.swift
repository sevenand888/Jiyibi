import Foundation

enum TxType: String, Codable, CaseIterable, Sendable {
    case expense = "支出"
    case income = "收入"
}

// Parser handles receipt layouts from Alipay and WeChat:
// - Alipay bill detail: merchant short name above "-1.00", 交易成功, 支付时间/付款方式/商品说明 rows,
//   no "支付宝" text on page; traps: 支付奖励2积分, ad amounts, 收款方全称 long name.
// - Alipay success: 支付成功 ¥1.00, merchant + ¥ amount row, 交易方式 花呗, ads below (200元 etc).
// - WeChat bill detail: merchant above "-1.00", 当前状态/支付时间(示例日期)/商品/商户全称/支付方式 零钱,
//   本服务由财付通提供; traps: 交易单号 long digits.
// - WeChat success: 支付成功, merchant above ¥ amount, 摇一摇有优惠; may have 微信支付 已支付¥ banner on top.

struct ParsedBill: Sendable {
    var amountCents: Int?
    var merchant: String = ""
    var platform: String = ""
    var category: String = "其他"
    var type: TxType = .expense
    var date: Date = Date()
    var paymentMethod: String = ""
    var product: String = ""
    var needsPendingReview: Bool = false
    var pendingReason: String = ""
    var blocksRuleLearning: Bool = false
    var matchedUserRule: Bool = false
    var productNeedsReview: Bool = false // 商品未识别到，大字暂用商户名占位，待人工确认
}

enum BillParser {
    private static var shanghaiCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal
    }

    private static let nonIncomeRefundPhrases = [
        "申请退款", "退款说明", "退款规则", "退款政策", "极速退款", "随时退",
        "过期自动退", "不支持退款", "不可退款", "退款中", "未退款", "可退款", "退换", "退改"
    ]

    private static let nonIncomeRecipientPhrases = [
        "收款方全称", "收款方名称", "收款方", "收款账户", "收款账号", "收款码", "向商家收款"
    ]

    private static let strongIncomeKeywords = [
        "工资", "薪资", "薪水", "发薪", "月薪", "已到账", "退款到账", "退款成功",
        "已退款", "转账收入", "收款成功", "已收款", "收到转账", "收红包", "报销到账",
        "到账", "奖金", "年终奖", "利息", "分红"
    ]

    private static let orderOrExpenseSignals = [
        "待使用", "已支付", "实付", "付款方式", "支付方式", "交易方式", "支付成功",
        "团购", "核销", "赠送好友", "再来一单", "去使用", "立即使用", "申请退款",
        "随时退", "过期自动退", "有效期", "前使用", "适用门店", "券号"
    ]

    private static let expiryDateKeywords = [
        "有效期至", "有效期", "可用时间", "使用期限", "使用时间", "到期时间",
        "到期", "过期时间", "截止时间", "截止", "兑换期限", "核销期限",
        "前使用", "请在"
    ]

    private static let paymentDateLabels = [
        "支付时间", "交易时间", "下单时间", "付款时间", "成交时间", "账单时间"
    ]

    static func isFutureDate(_ date: Date, relativeTo referenceDate: Date = Date()) -> Bool {
        let cal = shanghaiCalendar
        return cal.startOfDay(for: date) > cal.startOfDay(for: referenceDate)
    }

    static func looksLikeOrderOrExpenseText(in text: String) -> Bool {
        orderOrExpenseSignals.contains(where: { text.contains($0) })
    }

    /// Strict income detection: order/group-buy/pending-use/button copy defaults to expense;
    /// only explicit income semantics count as income.
    static func hasExplicitIncomeSignal(in text: String) -> Bool {
        var cleaned = text
        for phrase in nonIncomeRefundPhrases {
            cleaned = cleaned.replacingOccurrences(of: phrase, with: "")
        }
        for phrase in nonIncomeRecipientPhrases {
            cleaned = cleaned.replacingOccurrences(of: phrase, with: "")
        }
        if strongIncomeKeywords.contains(where: { cleaned.contains($0) }) {
            return true
        }
        let isOrderLike = looksLikeOrderOrExpenseText(in: text)
        if !isOrderLike {
            if cleaned.contains("收入") || (cleaned.contains("收款") && !cleaned.contains("付款")) {
                return true
            }
        }
        return false
    }

    static func detectType(in text: String) -> TxType {
        hasExplicitIncomeSignal(in: text) ? .income : .expense
    }

    static func parse(_ text: String, referenceDate: Date = Date(), resolveProductFallback: Bool = true, userRules: [CategoryRule]? = nil) -> ParsedBill {
        var p = ParsedBill()
        p.date = referenceDate
        let normalized = text
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "−", with: "-")
        let lines = normalized.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        p.platform = detectPlatform(text: normalized)
        p.type = detectType(in: normalized)

        let amount = extractAmount(lines: lines)
        p.amountCents = amount?.cents
        if let amount, amount.isPositiveSign, p.type == .expense, !looksLikeOrderOrExpenseText(in: normalized) {
            p.type = .income
        }
        p.merchant = extractMerchant(lines: lines, amountLineIndex: amount?.lineIndex)
        // Generic platform merchant names (e.g. Douyin group-buy) carry no info:
        // leave blank for the user to fill in what they actually bought.
        let genericMerchants = ["抖音生活服务商家", "抖音商家", "美团商家", "饿了么商家",
                                "淘宝商家", "天猫商家", "京东商家", "拼多多商家", "快手商家"]
        if genericMerchants.contains(where: { p.merchant.contains($0) }) { p.merchant = "" }
        p.product = labelValue(lines: lines, labels: ["商品说明", "商品"]) ?? ""
        p.paymentMethod = labelValue(lines: lines, labels: ["付款方式", "支付方式", "交易方式"]) ?? ""
        // Parse actual payment date BEFORE resolving category so meal-time split uses real time!
        if let d = extractDate(normalized, referenceDate: referenceDate), !isFutureDate(d, relativeTo: referenceDate) {
            p.date = d
        }
        let res = CategoryResolver.resolve(
            merchant: p.merchant,
            product: p.product,
            note: normalized,
            platform: p.platform,
            type: p.type,
            date: p.date,
            userRules: userRules ?? CategoryRuleStore.shared.activeRulesSnapshot()
        )
        p.category = res.category
        p.merchant = TxSemantics.cleanMerchant(p.merchant)
        if TxSemantics.isJunk(p.merchant) { p.merchant = "" }
        if resolveProductFallback {
            let resolved = TxSemantics.resolveProduct(p.product, merchant: p.merchant, category: p.category)
            p.product = resolved.product
            p.productNeedsReview = resolved.needsReview
        }
        p.needsPendingReview = res.needsPendingReview
        p.pendingReason = res.pendingReason
        p.blocksRuleLearning = res.blocksRuleLearning
        p.matchedUserRule = (res.source == .userRule)
        return p
    }

    /// Splits combined chat + screenshot OCR payload (`\n照片文字：\n...`) so user intent and OCR noise never mix.
    static func splitChatAndOCR(_ text: String) -> (utterance: String, ocr: String?) {
        for marker in ["\n照片文字：\n", "\n照片文字:\n", "\n照片文字：", "\n照片文字:"] {
            if let range = text.range(of: marker) {
                let utterance = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let ocr = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return (utterance, ocr.isEmpty ? nil : ocr)
            }
        }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
    }

    private static func explicitMealCategory(in utterance: String) -> String? {
        if utterance.contains("早饭") || utterance.contains("早餐") { return "餐饮·早餐" }
        if utterance.contains("午饭") || utterance.contains("午餐") { return "餐饮·午餐" }
        if utterance.contains("晚饭") || utterance.contains("晚餐") { return "餐饮·晚餐" }
        return nil
    }

    private struct MultiOrderMatch {
        let totalCents: Int
        let count: Int
        let keyword: String
        let merchant: String
    }

    /// Handles requests like "这两个鸭头订单记作今日晚饭" over multi-order OCR text,
    /// summing only order blocks matching the requested keyword.
    private static func extractTargetedMultiOrderAmount(userUtterance: String, ocrLines: [String]) -> MultiOrderMatch? {
        let pattern = #"(?:这\s*)?(\d{1,2}|[两二三四五六七八九十]{1,2})\s*(?:个|笔|单|份|件)\s*([^\s，,。！!]{1,12}?)\s*(?:订单|团购|外卖|单子|单|笔|记作|记成|记为|算作|算)"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: userUtterance, range: NSRange(userUtterance.startIndex..., in: userUtterance)),
              m.numberOfRanges >= 3,
              let countRange = Range(m.range(at: 1), in: userUtterance),
              let kwRange = Range(m.range(at: 2), in: userUtterance) else {
            return nil
        }
        guard let count = RelativeDateParser.parseSmallChineseNumber(String(userUtterance[countRange])),
              (2...10).contains(count) else {
            return nil
        }
        let rawKW = String(userUtterance[kwRange])
            .trimmingCharacters(in: CharacterSet(charactersIn: "的个笔单份件把是 \t"))
        let stopKeywords = ["订单", "团购", "外卖", "单子", "东西", "商品", "消费", "支出", "账单", "餐", "饭"]
        guard !rawKW.isEmpty, !stopKeywords.contains(rawKW) else { return nil }

        // Segment OCR lines into order blocks ending at each currency amount line.
        var matchedAmounts: [Int] = []
        var firstMerchant = ""
        var blockStart = 0
        for (i, line) in ocrLines.enumerated() {
            if skipWords.contains(where: { line.contains($0) }) { continue }
            if line.hasPrefix("原价") { continue }
            guard let cents = regexCents(#"[¥￥]\s*(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+(?:\.\d{1,2})?)"#, in: line) else {
                continue
            }
            let blockLines = Array(ocrLines[blockStart...i])
            blockStart = i + 1
            if blockLines.contains(where: { $0.localizedCaseInsensitiveContains(rawKW) }) {
                matchedAmounts.append(cents)
                if firstMerchant.isEmpty {
                    if let kwMerchant = blockLines.first(where: {
                        $0.localizedCaseInsensitiveContains(rawKW) && plausibleMerchant($0)
                    }) {
                        firstMerchant = kwMerchant
                    } else if let anyMerchant = blockLines.reversed().first(where: { plausibleMerchant($0) }) {
                        firstMerchant = anyMerchant
                    }
                }
            }
        }
        guard matchedAmounts.count == count else { return nil }
        return MultiOrderMatch(
            totalCents: matchedAmounts.reduce(0, +),
            count: count,
            keyword: rawKW,
            merchant: firstMerchant
        )
    }

    /// Chat-friendly local parser: recognizes colloquial amounts (e.g. "200块", "15.5元"),
    /// relative dates (e.g. "周六", "昨天", "上周五", "12月20号"), and strips command/date/amount
    /// tokens so note keeps clean content (e.g. "加一笔周六转给妈妈200块" -> note "转给妈妈").
    static func parseChatLocal(_ text: String, referenceDate: Date = Date(), userRules: [CategoryRule]? = nil) -> (bill: ParsedBill, hasExplicitDate: Bool) {
        let normalized = text
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "−", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let (userUtterance, ocrText) = splitChatAndOCR(normalized)

        // Chat + attached screenshot OCR path: keep user intent separate from OCR noise.
        if let ocrText {
            let ocrLines = ocrText.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            var p = ParsedBill()
            p.date = referenceDate
            p.platform = detectPlatform(text: ocrText)
            p.paymentMethod = labelValue(lines: ocrLines, labels: ["付款方式", "支付方式", "交易方式"]) ?? ""
            p.type = (hasExplicitIncomeSignal(in: userUtterance) || hasExplicitIncomeSignal(in: ocrText)) ? .income : .expense

            let userDateMatch = RelativeDateParser.extract(
                from: userUtterance,
                referenceDate: referenceDate,
                preservingTimeFrom: referenceDate
            )
            var hasExplicitDate = false
            if let userDateMatch, !isFutureDate(userDateMatch.date, relativeTo: referenceDate) {
                p.date = userDateMatch.date
                hasExplicitDate = true
            } else if let ocrDate = extractDate(ocrText, referenceDate: referenceDate),
                      !isFutureDate(ocrDate, relativeTo: referenceDate) {
                p.date = ocrDate
                hasExplicitDate = true
            }

            if let multi = extractTargetedMultiOrderAmount(userUtterance: userUtterance, ocrLines: ocrLines) {
                p.amountCents = multi.totalCents
                p.merchant = multi.merchant
                p.product = "\(multi.keyword) ×\(multi.count)"
            } else {
                let chatAmount = extractChatAmount(from: userUtterance)
                let ocrAmount = extractAmount(lines: ocrLines)
                if let chatAmount {
                    p.amountCents = chatAmount.cents
                } else if let ocrAmount {
                    p.amountCents = ocrAmount.cents
                    if ocrAmount.isPositiveSign, p.type == .expense, !looksLikeOrderOrExpenseText(in: ocrText) {
                        p.type = .income
                    }
                }
                p.merchant = extractMerchant(lines: ocrLines, amountLineIndex: ocrAmount?.lineIndex)
                let genericMerchants = ["抖音生活服务商家", "抖音商家", "美团商家", "饿了么商家",
                                        "淘宝商家", "天猫商家", "京东商家", "拼多多商家", "快手商家"]
                if genericMerchants.contains(where: { p.merchant.contains($0) }) { p.merchant = "" }

                let noteFromChat = extractChatNote(from: userUtterance, amountRange: chatAmount?.range)
                if !noteFromChat.isEmpty {
                    p.product = noteFromChat
                } else if let prod = labelValue(lines: ocrLines, labels: ["商品说明", "商品"]), plausibleMerchant(prod) {
                    p.product = prod
                }
            }

            if isFutureDate(p.date, relativeTo: referenceDate) {
                p.date = referenceDate
                hasExplicitDate = false
            }

            let resolveNote = p.product.isEmpty ? userUtterance : p.product
            let res = CategoryResolver.resolve(
                merchant: p.merchant,
                product: p.product,
                note: resolveNote,
                platform: p.platform,
                type: p.type,
                date: p.date,
                userRules: userRules ?? CategoryRuleStore.shared.activeRulesSnapshot()
            )
            p.category = res.category
            p.needsPendingReview = res.needsPendingReview
            p.pendingReason = res.pendingReason
            p.blocksRuleLearning = res.blocksRuleLearning
            p.matchedUserRule = (res.source == .userRule)
            if p.type == .expense,
               let meal = explicitMealCategory(in: userUtterance),
               res.source != .userRule || CategoryResolver.isDiningCategory(res.category) {
                p.category = meal
                p.needsPendingReview = false
                p.pendingReason = ""
            }
            p.merchant = TxSemantics.cleanMerchant(p.merchant)
        if TxSemantics.isJunk(p.merchant) { p.merchant = "" }
            let resolved = TxSemantics.resolveProduct(p.product, merchant: p.merchant, category: p.category)
            p.product = resolved.product
            p.productNeedsReview = resolved.needsReview
            return (p, hasExplicitDate)
        }

        // Chat-only path (no attached OCR block).
        let rules = userRules ?? CategoryRuleStore.shared.activeRulesSnapshot()
        let base = parse(normalized, referenceDate: referenceDate, resolveProductFallback: false, userRules: rules)
        var p = base

        let rawDateMatch = RelativeDateParser.extract(
            from: normalized,
            referenceDate: referenceDate,
            preservingTimeFrom: referenceDate
        )
        let dateMatch = rawDateMatch.flatMap { isFutureDate($0.date, relativeTo: referenceDate) ? nil : $0 }
        if let dateMatch {
            p.date = dateMatch.date
        } else {
            p.date = referenceDate
        }

        var matchedAmountRange: Range<String.Index>?
        if p.amountCents == nil {
            if let hit = extractChatAmount(from: normalized) {
                p.amountCents = hit.cents
                matchedAmountRange = hit.range
            }
        } else if let hit = extractChatAmount(from: normalized) {
            matchedAmountRange = hit.range
        }

        // Only synthesize chat note when OCR-style labels/merchants aren't dominating the text
        let looksLikeMultiLineOCR = normalized.contains("\n") && (
            normalized.contains("支付时间") || normalized.contains("交易单号") || normalized.contains("收款方全称")
            || normalized.contains("有效期") || normalized.contains("待使用") || normalized.contains("去使用")
            || normalized.contains("再来一单") || normalized.contains("距你")
        )
        if !looksLikeMultiLineOCR && p.product.isEmpty {
            let cleaned = extractChatNote(from: normalized, amountRange: matchedAmountRange)
            if !cleaned.isEmpty {
                p.product = cleaned
                // Avoid duplicating the chat sentence as both merchant and note
                if p.merchant == normalized || p.merchant.contains("加一笔") || p.merchant.contains("记一笔")
                    || (dateMatch != nil && p.merchant.contains(dateMatch!.matchedText))
                    || (matchedAmountRange != nil && p.merchant.contains(String(normalized[matchedAmountRange!]))) {
                    p.merchant = ""
                }
            }
        }

        if isFutureDate(p.date, relativeTo: referenceDate) {
            p.date = referenceDate
        }

        let res = CategoryResolver.resolve(
            merchant: p.merchant,
            product: p.product,
            note: p.product.isEmpty ? normalized : p.product,
            platform: p.platform,
            type: p.type,
            date: p.date,
            userRules: rules
        )
        p.category = res.category
        p.needsPendingReview = res.needsPendingReview
        p.pendingReason = res.pendingReason
        p.blocksRuleLearning = res.blocksRuleLearning
        p.matchedUserRule = (res.source == .userRule)
        if p.type == .expense,
           let meal = explicitMealCategory(in: normalized),
           res.source != .userRule || CategoryResolver.isDiningCategory(res.category) {
            p.category = meal
            p.needsPendingReview = false
            p.pendingReason = ""
        }
        p.merchant = TxSemantics.cleanMerchant(p.merchant)
        if TxSemantics.isJunk(p.merchant) { p.merchant = "" }
        let resolved = TxSemantics.resolveProduct(p.product, merchant: p.merchant, category: p.category)
        p.product = resolved.product
        p.productNeedsReview = resolved.needsReview
        return (p, dateMatch != nil)
    }

    private static func extractChatAmount(from text: String) -> (cents: Int, range: Range<String.Index>)? {
        let patterns = [
            #"[¥￥]\s*(\d{1,6}(?:,\d{3})*(?:\.\d{1,2})?)"#,
            #"(\d{1,6}(?:,\d{3})*(?:\.\d{1,2})?)\s*(?:块(?:\s*\d{1,2}\s*毛?)?|元|rmb|RMB)"#,
            #"(?:花了|消费|付了|转了|转账|转给[^0-9]{0,8}|给了|收入|赚了|收到)\s*(\d{1,6}(?:,\d{3})*(?:\.\d{1,2})?)"#
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  m.numberOfRanges > 1,
                  let numRange = Range(m.range(at: 1), in: text),
                  let fullRange = Range(m.range(at: 0), in: text) else { continue }
            let cleaned = String(text[numRange]).replacingOccurrences(of: ",", with: "")
            guard let val = Double(cleaned), val > 0, val < 1_000_000 else { continue }
            // When pattern 3 matches "转给妈妈200", only return the numeric range to strip so "转给妈妈" stays!
            let stripRange: Range<String.Index>
            if pattern.hasPrefix("(?:花了") {
                stripRange = numRange
            } else {
                stripRange = fullRange
            }
            return (Int((val * 100).rounded()), stripRange)
        }
        return nil
    }

    private static func extractChatNote(from text: String, amountRange: Range<String.Index>?) -> String {
        var s = text
        if let amountRange {
            s.replaceSubrange(amountRange, with: " ")
        }
        s = RelativeDateParser.stripDateExpressions(from: s, stripTrailingFillers: false)
        // Strip leading chat command phrasing
        let leadings = [
            "帮我记一笔", "帮我加一笔", "帮我记一下", "帮我记账", "帮我记录", "帮我记", "帮我",
            "请记一笔", "请加一笔", "请记录", "请",
            "添加一笔", "新增一笔", "记录一笔", "记一笔", "加一笔", "补一笔", "补记一笔", "补记",
            "记一下", "记账", "记录"
        ]
        var changed = true
        var guardCount = 0
        while changed && guardCount < 4 {
            changed = false
            guardCount += 1
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n，,。！!：:;；"))
            for prefix in leadings where s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                changed = true
                break
            }
        }
        // Strip standalone leftover "花费"/"花了"/"块钱" wrappers without touching real words
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n，,。！!：:;；"))
        for suffix in ["花费", "消费", "花的", "付的", "块钱", "块", "元"] {
            if s.hasSuffix(suffix) && s.count > suffix.count {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n，,。！!：:;；"))
            }
        }
        if ["花费", "消费", "花了", "付了", "花的", "钱"].contains(s) {
            return ""
        }
        return s
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!：:;；"))
    }

    private static func detectPlatform(text: String) -> String {
        if text.contains("支付宝") || text.contains("花呗") || text.contains("收款方全称") ||
            text.contains("支付奖励") || text.contains("账单分类") {
            return "支付宝"
        }
        if text.contains("微信") || text.contains("财付通") || text.contains("商户全称") ||
            text.contains("全部账单") || text.contains("零钱") || text.contains("摇一摇") {
            return "微信"
        }
        if text.contains("云闪付") { return "云闪付" }
        return ""
    }

    private static let skipWords = ["余额", "可用", "优惠", "红包", "积分", "立减", "体验金",
                                    "广告", "额度", "领取", "摇一摇", "支付有礼", "券",
                                    "划线", "门市价", "原价", "消费返", "返现"]

    /// Returns cents + index of the line the amount was found on (merchant sits above it).
    private static func extractAmount(lines: [String]) -> (cents: Int, lineIndex: Int, isPositiveSign: Bool)? {
        // 1) negative amount on bill detail pages: -1.00
        for (i, line) in lines.enumerated() {
            if skipWords.contains(where: { line.contains($0) }) { continue }
            if let v = regexCents(#"^-\s*[¥￥]?\s*(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+\.\d{1,2})$"#, in: line) {
                return (v, i, false)
            }
        }
        // 1b) positive signed amount on refund/income detail pages: +10.00
        for (i, line) in lines.enumerated() {
            if skipWords.contains(where: { line.contains($0) }) { continue }
            if let v = regexCents(#"^\+\s*[¥￥]?\s*(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+\.\d{1,2})$"#, in: line) {
                return (v, i, true)
            }
        }
        // 2) labelled amount
        for (i, line) in lines.enumerated() {
            if skipWords.contains(where: { line.contains($0) }) { continue }
            for label in ["实付", "支付金额", "付款金额", "已支付", "合计"] where line.contains(label) {
                if let v = regexCents(#"[¥￥]?\s*(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+\.\d{1,2})"#, in: line) {
                    return (v, i, false)
                }
            }
        }
        // 3) first ¥ amount (big amount on success pages; ads below come later, never take largest)
        for (i, line) in lines.enumerated() {
            if skipWords.contains(where: { line.contains($0) }) { continue }
            if let v = regexCents(#"[¥￥]\s*(\d{1,3}(?:,\d{3})*(?:\.\d{1,2})?|\d+(?:\.\d{1,2})?)"#, in: line) {
                return (v, i, false)
            }
        }
        return nil
    }

    private static func regexCents(_ pattern: String, in s: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        let cleaned = String(s[r]).replacingOccurrences(of: ",", with: "")
        guard let v = Double(cleaned), v > 0, v < 1_000_000 else { return nil }
        return Int((v * 100).rounded())
    }

    private static let badMerchantLines = ["账单详情", "全部账单", "支付成功", "交易成功", "完成",
                                           "摇一摇", "支付有礼", "账单管理", "账单服务", "微信支付",
                                           "支付宝", "已支付", "返回商家", "回首页", "更多", "广告",
                                           "距你", "距离", "有效期", "可用时间", "使用期限", "使用时间",
                                           "到期", "过期时间", "截止", "赠送好友", "再来一单", "去使用",
                                           "立即使用", "申请退款", "随时退", "过期自动退", "待使用",
                                           "已使用", "待付款", "已完成", "待评价", "去评价", "我的订单",
                                           "全部订单", "查看详情", "联系商家", "核销", "已售", "月售",
                                           "好评", "仅剩", "前使用", "适用门店", "券号",
                                           "消费返", "预约", "配送地址", "划线", "门市价", "原价"]

    private static func plausibleMerchant(_ line: String) -> Bool {
        if line.count < 2 || line.count > 30 { return false }
        if line.contains("¥") || line.contains("￥") { return false }
        if badMerchantLines.contains(where: { line.contains($0) }) { return false }
        if line == "团购" || line == "团购订单" { return false }
        if line.range(of: #"\d+(?:\.\d+)?\s*(?:km|公里|米)\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
        if line.range(of: #"^\d"#, options: .regularExpression) != nil { return false }
        if line.range(of: #"^\d{1,2}:\d{2}"#, options: .regularExpression) != nil { return false }
        return true
    }

    private static func extractMerchant(lines: [String], amountLineIndex: Int?) -> String {
        // merchant short name sits directly above the amount on all four page types
        if let idx = amountLineIndex, idx > 0 {
            for j in stride(from: idx - 1, through: max(0, idx - 3), by: -1) {
                if plausibleMerchant(lines[j]) { return lines[j] }
            }
        }
        // Alipay success: merchant row is above 交易方式
        if let i = lines.firstIndex(where: { $0.contains("交易方式") }), i > 0 {
            // strip trailing ¥ amount if OCR merged the row
            let candidate = lines[i - 1]
                .replacingOccurrences(of: #"[¥￥]\s*[\d,.]+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if plausibleMerchant(candidate) { return candidate }
        }
        if let v = labelValue(lines: lines, labels: ["收款方全称", "商户全称", "商户名称", "收款方", "付款给"]) {
            return v
        }
        // merchant row merged with its amount, e.g. "抖音生活服务商家 ¥ 9.90"
        let labelPrefixes = ["付款方式", "支付方式", "交易方式", "支付时间", "商品说明", "商品"]
        for line in lines {
            if labelPrefixes.contains(where: { line.hasPrefix($0) }) { continue }
            let candidate = line
                .replacingOccurrences(of: #"[¥￥]\s*[\d,.]+.*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if plausibleMerchant(candidate) { return candidate }
        }
        return ""
    }

    /// Value after a row label, whether OCR merged label+value into one line or split them.
    private static func labelValue(lines: [String], labels: [String]) -> String? {
        for (i, line) in lines.enumerated() {
            for label in labels.sorted(by: { $0.count > $1.count }) where line.hasPrefix(label) {
                var rest = String(line.dropFirst(label.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "：: 　>›"))
                if rest.count >= 1 && !rest.contains("¥") && rest != "说明" {
                    return rest
                }
                if i + 1 < lines.count {
                    rest = lines[i + 1].trimmingCharacters(in: CharacterSet(charactersIn: "：: 　>›"))
                    let knownLabels = ["支付时间", "付款方式", "支付方式", "交易方式", "商品说明", "商品",
                                       "支付奖励", "收单机构", "清算机构", "收款方全称", "商户全称",
                                       "当前状态", "交易单号", "商户单号", "账单分类", "标签", "更多"]
                    if rest.count >= 1 && !rest.contains("¥") && !knownLabels.contains(rest) { return rest }
                }
            }
        }
        return nil
    }

    static func guessCategory(merchant: String, text: String, type: TxType, date: Date = Date()) -> String {
        CategorySystem.guessCategory(merchant: merchant, text: text, type: type, date: date)
    }

    private static func extractDate(_ text: String, referenceDate: Date = Date()) -> Date? {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var skipNextAsExpiryValue = false
        var labelledCandidates: [Date] = []
        var otherCandidates: [Date] = []

        for line in lines {
            if skipNextAsExpiryValue {
                skipNextAsExpiryValue = false
                if !paymentDateLabels.contains(where: { line.contains($0) }) {
                    continue
                }
            }
            if expiryDateKeywords.contains(where: { line.contains($0) }) {
                let hasInlineDate = parseDateTime(from: line) != nil
                    || line.range(of: #"\d{4}[-/.年]\d{1,2}[-/.月]\d{1,2}"#, options: .regularExpression) != nil
                if !hasInlineDate {
                    skipNextAsExpiryValue = true
                }
                continue
            }
            guard let d = parseDateTime(from: line), !isFutureDate(d, relativeTo: referenceDate) else {
                continue
            }
            if paymentDateLabels.contains(where: { line.contains($0) }) {
                labelledCandidates.append(d)
            } else {
                otherCandidates.append(d)
            }
        }
        return labelledCandidates.first ?? otherCandidates.first
    }

    private static func parseDateTime(from text: String) -> Date? {
        guard let re = try? NSRegularExpression(pattern: #"\d{4}[-/年]\d{1,2}[-/月]\d{1,2}[日号]?\s+\d{1,2}:\d{2}(:\d{2})?"#),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range, in: text) else {
            return nil
        }
        let s = String(text[r])
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for p in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm:ss",
                  "yyyy/MM/dd HH:mm", "yyyy年M月d日 HH:mm:ss", "yyyy年M月d日 HH:mm",
                  "yyyy年M月d号 HH:mm:ss", "yyyy年M月d号 HH:mm"] {
            fmt.dateFormat = p
            if let d = fmt.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - Relative Chinese Date/Time Parser (Shared by Chat, BillParser, ChatCorrection, AIParser)

struct RelativeDateMatch: Equatable {
    var date: Date
    var matchedText: String
    var matchedTimeText: String?
    var hasExplicitTime: Bool
}

enum RelativeDateParser {
    private static var shanghaiCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal
    }

    private static let weekdayMap: [String: Int] = [
        "一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "日": 7, "天": 7
    ]

    private static let datePatterns: [String] = [
        #"\d{4}[-/年]\d{1,2}[-/月]\d{1,2}[日号]?\s+\d{1,2}:\d{2}(?::\d{2})?"#,
        #"\d{4}[-/年]\d{1,2}[-/月]\d{1,2}[日号]?"#,
        #"上(?:个)?月\s*\d{1,2}\s*[日号]"#,
        #"\d{1,2}\s*月\s*\d{1,2}\s*[日号]"#,
        #"(?<![\d.])(?:0?[1-9]|1[0-2])[/-](?:0?[1-9]|[12]\d|3[01])(?![\d.])"#,
        #"上(?:个)?(?:周|星期|礼拜)[一二三四五六日天]"#,
        #"(?:这|本)(?:个)?(?:周|星期|礼拜)[一二三四五六日天]"#,
        #"(?:周|星期|礼拜)[一二三四五六日天]"#,
        #"大前天|前天|昨天|昨日|今天|今日"#,
        #"(?:\d{1,2}|[一二三四五六七八九十]{1,2})天前"#
    ]

    private static let timePatterns: [String] = [
        #"(?<![\d:.])\d{1,2}[:：]\d{2}(?:[:：]\d{2})?(?![\d])"#,
        #"(?:凌晨|早上|早晨|上午|中午|下午|傍晚|晚上|夜里)?\s*(?:\d{1,2}|[零一二两三四五六七八九十]{1,2})\s*点(?:\s*半|\s*一刻|\s*三刻|\s*\d{1,2}\s*分?)?(?![都也东儿子头评赞餐外])"#
    ]

    static func extract(
        from text: String,
        referenceDate: Date = Date(),
        preservingTimeFrom timeSource: Date? = nil
    ) -> RelativeDateMatch? {
        let cal = shanghaiCalendar
        let baseTimeDate = timeSource ?? referenceDate
        let baseTimeComps = cal.dateComponents([.hour, .minute, .second], from: baseTimeDate)
        let defaultHour = baseTimeComps.hour ?? 12
        let defaultMinute = baseTimeComps.minute ?? 0
        let defaultSecond = baseTimeComps.second ?? 0

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let timeHit = extractTime(from: trimmed)

        // 1) Full datetime: 2026-12-20 14:30(:00)
        if let m = firstRegexMatch(#"(\d{4})[-/年](\d{1,2})[-/月](\d{1,2})[日号]?\s+(\d{1,2})[:：](\d{2})(?:[:：](\d{2}))?"#, in: trimmed),
           let y = Int(m.groups[0]), let mo = Int(m.groups[1]), let d = Int(m.groups[2]),
           let h = Int(m.groups[3]), let mi = Int(m.groups[4]),
           let date = validatedDate(cal: cal, year: y, month: mo, day: d, hour: h, minute: mi, second: Int(m.groups[5]) ?? 0) {
            return RelativeDateMatch(date: date, matchedText: m.full, matchedTimeText: nil, hasExplicitTime: true)
        }

        // 2) Full date: 2026-12-20 / 2026年12月20号
        if let m = firstRegexMatch(#"(\d{4})[-/年](\d{1,2})[-/月](\d{1,2})[日号]?"#, in: trimmed),
           let y = Int(m.groups[0]), let mo = Int(m.groups[1]), let d = Int(m.groups[2]),
           let date = validatedDate(
                cal: cal,
                year: y,
                month: mo,
                day: d,
                hour: timeHit?.hour ?? defaultHour,
                minute: timeHit?.minute ?? defaultMinute,
                second: timeHit?.second ?? defaultSecond
           ) {
            return RelativeDateMatch(
                date: date,
                matchedText: m.full,
                matchedTimeText: timeHit?.full,
                hasExplicitTime: timeHit != nil
            )
        }

        // 3) 上(个)月X号/日
        if let m = firstRegexMatch(#"上(?:个)?月\s*(\d{1,2})\s*[日号]"#, in: trimmed),
           let d = Int(m.groups[0]),
           let prevMonthDate = cal.date(byAdding: .month, value: -1, to: referenceDate) {
            let pm = cal.dateComponents([.year, .month], from: prevMonthDate)
            if let y = pm.year, let mo = pm.month,
               let date = validatedDate(
                    cal: cal,
                    year: y,
                    month: mo,
                    day: d,
                    hour: timeHit?.hour ?? defaultHour,
                    minute: timeHit?.minute ?? defaultMinute,
                    second: timeHit?.second ?? defaultSecond
               ) {
                return RelativeDateMatch(date: date, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
            }
        }

        // 4) M月D号/日 (if > 1 day in the future vs referenceDate, roll back 1 year)
        if let m = firstRegexMatch(#"(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]"#, in: trimmed),
           let mo = Int(m.groups[0]), let d = Int(m.groups[1]),
           let date = resolveMonthDay(
                cal: cal,
                month: mo,
                day: d,
                referenceDate: referenceDate,
                hour: timeHit?.hour ?? defaultHour,
                minute: timeHit?.minute ?? defaultMinute,
                second: timeHit?.second ?? defaultSecond
           ) {
            return RelativeDateMatch(date: date, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
        }

        // 5) Short MM-DD / MM/DD (bounded so numbers/decimals/amounts never trigger)
        if let m = firstRegexMatch(#"(?<![\d.])(0?[1-9]|1[0-2])[/-](0?[1-9]|[12]\d|3[01])(?![\d.])"#, in: trimmed),
           let mo = Int(m.groups[0]), let d = Int(m.groups[1]),
           let date = resolveMonthDay(
                cal: cal,
                month: mo,
                day: d,
                referenceDate: referenceDate,
                hour: timeHit?.hour ?? defaultHour,
                minute: timeHit?.minute ?? defaultMinute,
                second: timeHit?.second ?? defaultSecond
           ) {
            return RelativeDateMatch(date: date, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
        }

        // 6) Relative weekdays (Monday = 1 ... Sunday = 7)
        let refDayStart = cal.startOfDay(for: referenceDate)
        let refMonBased = (cal.component(.weekday, from: refDayStart) + 5) % 7 + 1

        // 6a) 上(个)周X / 上星期X / 上礼拜X -> previous calendar week (Mon..Sun)
        if let m = firstRegexMatch(#"上(?:个)?(?:周|星期|礼拜)([一二三四五六日天])"#, in: trimmed),
           let target = weekdayMap[m.groups[0]],
           let thisMonday = cal.date(byAdding: .day, value: -(refMonBased - 1), to: refDayStart),
           let dayDate = cal.date(byAdding: .day, value: -7 + (target - 1), to: thisMonday),
           let finalDate = applyTime(cal: cal, on: dayDate, hour: timeHit?.hour ?? defaultHour, minute: timeHit?.minute ?? defaultMinute, second: timeHit?.second ?? defaultSecond) {
            return RelativeDateMatch(date: finalDate, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
        }

        // 6b) 这/本(个)周X -> current calendar week (Mon..Sun)
        if let m = firstRegexMatch(#"(?:这|本)(?:个)?(?:周|星期|礼拜)([一二三四五六日天])"#, in: trimmed),
           let target = weekdayMap[m.groups[0]],
           let thisMonday = cal.date(byAdding: .day, value: -(refMonBased - 1), to: refDayStart),
           let dayDate = cal.date(byAdding: .day, value: target - 1, to: thisMonday),
           let finalDate = applyTime(cal: cal, on: dayDate, hour: timeHit?.hour ?? defaultHour, minute: timeHit?.minute ?? defaultMinute, second: timeHit?.second ?? defaultSecond) {
            return RelativeDateMatch(date: finalDate, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
        }

        // 6c) Bare 周X / 星期X / 礼拜X -> most recent past occurrence (0 days ago if today matches)
        if let m = firstRegexMatch(#"(?:周|星期|礼拜)([一二三四五六日天])"#, in: trimmed),
           let target = weekdayMap[m.groups[0]] {
            let daysBack = (refMonBased - target + 7) % 7
            if let dayDate = cal.date(byAdding: .day, value: -daysBack, to: refDayStart),
               let finalDate = applyTime(cal: cal, on: dayDate, hour: timeHit?.hour ?? defaultHour, minute: timeHit?.minute ?? defaultMinute, second: timeHit?.second ?? defaultSecond) {
                return RelativeDateMatch(date: finalDate, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
            }
        }

        // 7) Relative day words
        let dayWordOffsets: [(String, Int)] = [
            ("大前天", -3), ("前天", -2), ("昨天", -1), ("昨日", -1), ("今天", 0), ("今日", 0)
        ]
        for (word, offset) in dayWordOffsets {
            if trimmed.contains(word),
               let dayDate = cal.date(byAdding: .day, value: offset, to: refDayStart),
               let finalDate = applyTime(cal: cal, on: dayDate, hour: timeHit?.hour ?? defaultHour, minute: timeHit?.minute ?? defaultMinute, second: timeHit?.second ?? defaultSecond) {
                return RelativeDateMatch(date: finalDate, matchedText: word, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
            }
        }

        // 8) N天前
        if let m = firstRegexMatch(#"(\d{1,2}|[一二三四五六七八九十]{1,2})天前"#, in: trimmed),
           let days = parseSmallChineseNumber(m.groups[0]),
           (1...90).contains(days),
           let dayDate = cal.date(byAdding: .day, value: -days, to: refDayStart),
           let finalDate = applyTime(cal: cal, on: dayDate, hour: timeHit?.hour ?? defaultHour, minute: timeHit?.minute ?? defaultMinute, second: timeHit?.second ?? defaultSecond) {
            return RelativeDateMatch(date: finalDate, matchedText: m.full, matchedTimeText: timeHit?.full, hasExplicitTime: timeHit != nil)
        }

        // 9) Time-only (e.g. "下午3点半", "14:30") applied to baseTimeDate's day
        if let timeHit,
           let finalDate = applyTime(cal: cal, on: baseTimeDate, hour: timeHit.hour, minute: timeHit.minute, second: timeHit.second) {
            return RelativeDateMatch(date: finalDate, matchedText: timeHit.full, matchedTimeText: timeHit.full, hasExplicitTime: true)
        }

        return nil
    }

    /// Parses ISO / Chinese date strings returned by AI (supports date-only and date+time).
    static func parseAIDate(_ raw: String, preservingTimeFrom timeSource: Date = Date()) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for pattern in [
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
            "yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd HH:mm",
            "yyyy年M月d日 HH:mm:ss", "yyyy年M月d日 HH:mm",
            "yyyy年M月d号 HH:mm:ss", "yyyy年M月d号 HH:mm"
        ] {
            fmt.dateFormat = pattern
            if let d = fmt.date(from: s) { return d }
        }
        let cal = shanghaiCalendar
        let baseComps = cal.dateComponents([.hour, .minute, .second], from: timeSource)
        for pattern in ["yyyy-MM-dd", "yyyy/MM/dd", "yyyy年M月d日", "yyyy年M月d号"] {
            fmt.dateFormat = pattern
            if let d = fmt.date(from: s),
               let merged = applyTime(cal: cal, on: d, hour: baseComps.hour ?? 12, minute: baseComps.minute ?? 0, second: baseComps.second ?? 0) {
                return merged
            }
        }
        return nil
    }

    /// Removes date/time expressions from text so date phrasing never pollutes note or merchant.
    static func stripDateExpressions(from text: String, stripTrailingFillers: Bool = false) -> String {
        var s = text
        for pattern in datePatterns {
            s = replaceRegex(pattern, in: s, with: " ")
        }
        for pattern in timePatterns {
            s = replaceRegex(pattern, in: s, with: " ")
        }
        // Clean stray date prepositions only when surrounding text was removed
        let tokensToDrop = ["那天", "那日", "当天", "这一天", "这天", "时间", "日期", "账单时间", "账单日期", "发生时间"]
        for tok in tokensToDrop where s.trimmingCharacters(in: .whitespacesAndNewlines) == tok {
            s = ""
        }
        s = s
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：: \t\r\n"))

        if stripTrailingFillers {
            let fillers = ["花费", "消费", "花的", "付的", "转的", "记在", "算在", "记录", "记的", "账单", "这笔", "那笔", "的时候", "时候", "当天", "那天", "这天", "的", "在", "于", "是"]
            var changed = true
            var guardCount = 0
            while changed && guardCount < 8 {
                changed = false
                guardCount += 1
                s = s.trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：: \t\r\n"))
                for f in fillers {
                    if s == f {
                        s = ""
                        changed = true
                        break
                    }
                    if s.hasPrefix(f) && ["在", "于", "是", "记在", "算在", "这笔", "那笔", "账单"].contains(f) {
                        s = String(s.dropFirst(f.count))
                        changed = true
                        break
                    }
                    if s.hasSuffix(f) && ["花费", "消费", "花的", "付的", "转的", "记录", "记的", "的时候", "时候", "当天", "那天", "这天", "的"].contains(f) {
                        s = String(s.dropLast(f.count))
                        changed = true
                        break
                    }
                }
            }
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：: \t\r\n"))
    }

    // MARK: - Private helpers

    private struct TimeHit {
        let full: String
        let hour: Int
        let minute: Int
        let second: Int
    }

    private static func extractTime(from text: String) -> TimeHit? {
        if let m = firstRegexMatch(#"(?<![\d:.])(\d{1,2})[:：](\d{2})(?:[:：](\d{2}))?(?![\d])"#, in: text),
           let h = Int(m.groups[0]), let mi = Int(m.groups[1]),
           (0...23).contains(h), (0...59).contains(mi) {
            let sec = Int(m.groups[2]) ?? 0
            return TimeHit(full: m.full, hour: h, minute: mi, second: (0...59).contains(sec) ? sec : 0)
        }
        if let m = firstRegexMatch(
            #"(凌晨|早上|早晨|上午|中午|下午|傍晚|晚上|夜里)?\s*(\d{1,2}|[零一二两三四五六七八九十]{1,2})\s*点(?:\s*(半)|\s*(一刻)|\s*(三刻)|\s*(\d{1,2})\s*分?)?(?![都也东儿子头评赞餐外])"#,
            in: text
        ), var hour = parseSmallChineseNumber(m.groups[1]) {
            let period = m.groups[0]
            if ["下午", "傍晚", "晚上", "夜里"].contains(period), (1...11).contains(hour) {
                hour += 12
            } else if period == "中午", (1...2).contains(hour) {
                hour += 12
            } else if period == "凌晨", hour == 12 {
                hour = 0
            }
            let minute: Int
            if !m.groups[2].isEmpty { minute = 30 }
            else if !m.groups[3].isEmpty { minute = 15 }
            else if !m.groups[4].isEmpty { minute = 45 }
            else if let explicitMin = Int(m.groups[5]) { minute = explicitMin }
            else { minute = 0 }
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            return TimeHit(full: m.full, hour: hour, minute: minute, second: 0)
        }
        return nil
    }

    private static func resolveMonthDay(
        cal: Calendar,
        month: Int,
        day: Int,
        referenceDate: Date,
        hour: Int,
        minute: Int,
        second: Int
    ) -> Date? {
        let refYear = cal.component(.year, from: referenceDate)
        guard let candidate = validatedDate(cal: cal, year: refYear, month: month, day: day, hour: hour, minute: minute, second: second) else {
            return nil
        }
        // If more than 1 day in the future (e.g. saying "12月20号" on Jan 5), treat as last year.
        if let tomorrowEnd = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: referenceDate)),
           candidate > tomorrowEnd.addingTimeInterval(86_399) {
            return validatedDate(cal: cal, year: refYear - 1, month: month, day: day, hour: hour, minute: minute, second: second)
        }
        return candidate
    }

    private static func validatedDate(cal: Calendar, year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = cal
        comps.timeZone = cal.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let d = cal.date(from: comps) else { return nil }
        let check = cal.dateComponents([.year, .month, .day], from: d)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return d
    }

    private static func applyTime(cal: Calendar, on day: Date, hour: Int, minute: Int, second: Int) -> Date? {
        let dc = cal.dateComponents([.year, .month, .day], from: day)
        guard let y = dc.year, let mo = dc.month, let d = dc.day else { return nil }
        return validatedDate(cal: cal, year: y, month: mo, day: d, hour: hour, minute: minute, second: second)
    }

    static func parseSmallChineseNumber(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        let digits: [Character: Int] = [
            "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        if s == "十" { return 10 }
        if s.count == 1, let ch = s.first, let v = digits[ch] { return v }
        if s.hasPrefix("十"), s.count == 2, let last = s.last, let v = digits[last] { return 10 + v }
        if s.hasSuffix("十"), s.count == 2, let first = s.first, let v = digits[first] { return v * 10 }
        if s.count == 3 {
            let chars = Array(s)
            if chars[1] == "十", let a = digits[chars[0]], let b = digits[chars[2]] {
                return a * 10 + b
            }
        }
        return nil
    }

    private static func firstRegexMatch(_ pattern: String, in text: String) -> (full: String, groups: [String])? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let fullRange = Range(m.range(at: 0), in: text) else {
            return nil
        }
        var groups: [String] = []
        for idx in 1..<m.numberOfRanges {
            if let r = Range(m.range(at: idx), in: text) {
                groups.append(String(text[r]))
            } else {
                groups.append("")
            }
        }
        return (String(text[fullRange]), groups)
    }

    private static func replaceRegex(_ pattern: String, in text: String, with replacement: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return re.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
    }
}

func yuan(_ v: Double) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.minimumFractionDigits = 2
    f.maximumFractionDigits = 2
    return "¥" + (f.string(from: NSNumber(value: v)) ?? "0.00")
}
