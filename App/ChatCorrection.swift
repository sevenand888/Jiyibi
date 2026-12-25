import Foundation

// MARK: - Context-Aware Chat Bookkeeping Correction (Req 3)
// Detects correction utterances ("应该记录xxxx", "不是X是Y", "改成...", "记错了...")
// and extracts ONLY the corrected value/fields — correction phrasing MUST NEVER leak
// into note, merchant, or product.

enum ChatCorrectionField: String, Equatable {
    case note
    case merchant
    case category
    case amount
    case type
    case date
    case general
}

struct ChatCorrectionIntent: Equatable {
    let field: ChatCorrectionField
    let rawInput: String
    let cleanedText: String
    let replaceFrom: String?
    let replaceTo: String?
    let extractedAmountCents: Int?
    let extractedType: TxType?
    let extractedCategory: String?
    var extractedDate: Date? = nil
    var hasDateCorrection: Bool { extractedDate != nil }
}

enum ChatCorrection {
    private static let leadingPhrases: [String] = [
        "不好意思，", "不好意思,", "不好意思",
        "对不起，", "对不起,", "对不起",
        "不对不对，", "不对不对,", "不对不对",
        "不对，", "不对,", "不对",
        "记错了，", "记错了,", "记错了",
        "写错了，", "写错了,", "写错了",
        "说错了，", "说错了,", "说错了",
        "打错了，", "打错了,", "打错了",
        "搞错了，", "搞错了,", "搞错了",
        "弄错了，", "弄错了,", "弄错了",
        "应该记录为", "应该记录成", "应该记录",
        "应该记为", "应该记成", "应该记作", "应该记",
        "帮我改为", "帮我改成", "帮我更正为", "帮我更正成", "帮我改成", "帮我改",
        "请改为", "请改成", "请更正为", "请更正成",
        "更正为", "更正成", "更正",
        "纠正为", "纠正成", "纠正一下", "纠正",
        "修改为", "修改成", "修改",
        "重新记为", "重新记成", "重新记录", "重新记",
        "其实应该记", "其实应该是", "其实是", "其实花了", "其实付了", "其实收了", "其实",
        "应该是", "应该",
        "改为", "改成", "换成", "换为"
    ]

    private static let fieldPrefixes: [(ChatCorrectionField, [String])] = [
        (.note, ["备注改成", "备注改为", "备注应该是", "备注应该记", "备注是", "备注写", "备注：", "备注:", "详情分别是", "详情是", "商品是", "买的是"]),
        (.merchant, ["商户名改成", "商户名改为", "商户名应该是", "商户名是", "商户改成", "商户改为", "商户应该是", "商户是", "商家名是", "商家改成", "商家改为", "商家是", "店名改成", "店名是", "店铺名是", "店铺改成", "店铺是"]),
        (.type, ["收支类型改成", "收支类型改为", "收支类型应该是", "收支类型是", "收支改成", "收支改为", "收支应该是", "收支是", "类型改成", "类型改为", "类型应该是", "类型是", "类型：", "类型:"]),
        (.category, ["分类改成", "分类改为", "分类应该是", "分类是", "类别改成", "类别改为", "类别是"]),
        (.date, ["账单时间改成", "账单时间改为", "账单时间应该是", "账单时间是", "账单日期改成", "账单日期改为", "账单日期应该是", "账单日期是", "发生时间改成", "发生时间改为", "发生时间是", "时间改成", "时间改为", "时间应该是", "时间是", "时间：", "时间:", "日期改成", "日期改为", "日期应该是", "日期是", "日期：", "日期:", "哪天改成", "哪天改为", "记在", "算在"]),
        (.amount, ["金额改成", "金额改为", "金额应该是", "金额是", "价格改成", "价格是", "花了"])
    ]

    private static let triggerKeywords: [String] = [
        "应该记录", "应该记成", "应该记为", "应该记", "应该是",
        "记错了", "写错了", "说错了", "打错了", "搞错了", "弄错了",
        "改成", "改为", "更正为", "更正成", "更正", "纠正",
        "换为", "换成", "修改为", "修改成", "重新记",
        "不对，", "不对,", "其实是", "其实花了", "其实付了", "其实收了"
    ]

    /// Detects if `rawInput` is a correction referring to the previous card/transaction.
    static func detect(
        _ rawInput: String,
        hasPreviousContext: Bool,
        referenceDate: Date = Date(),
        baseDate: Date? = nil
    ) -> ChatCorrectionIntent? {
        guard hasPreviousContext else { return nil }
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        let timeBase = baseDate ?? referenceDate

        // 1) "不是 X 是 Y" / "不是 X，是 Y" / "不是 X 而是 Y"
        if let nsRange = firstMatch(
            pattern: #"^(?:不对[，,\s]*)?(?:记错了[，,\s]*)?(?:说错了[，,\s]*)?(?:写错了[，,\s]*)?不是\s*(.+?)\s*[，,]?\s*(?:而)?是\s*(.+?)[。！!]?$"#,
            in: trimmed
        ), nsRange.count == 2 {
            let fromVal = cleanValue(nsRange[0])
            let toVal = cleanValue(nsRange[1])
            if !toVal.isEmpty {
                let dateMatch = RelativeDateParser.extract(from: toVal, referenceDate: referenceDate, preservingTimeFrom: timeBase)
                let toWithoutDate = dateMatch != nil ? RelativeDateParser.stripDateExpressions(from: toVal, stripTrailingFillers: true) : toVal
                let amountInfo = extractAmountAndResidual(from: toWithoutDate)
                let typeVal = extractType(from: toVal)
                let residualNoType = stripTypeWords(from: amountInfo.residual, type: typeVal)
                let fromIsTypeWord = ["支出", "收入", "消费", "花钱", "收款"].contains(fromVal)
                let isTypeCorrection = typeVal != nil && (fromIsTypeWord || (dateMatch == nil && residualNoType.isEmpty))
                let isDateCorrection = dateMatch != nil && amountInfo.cents == nil && !isTypeCorrection && residualNoType.isEmpty
                let catVal = isDateCorrection ? nil : explicitCategory(from: residualNoType.isEmpty ? amountInfo.residual : residualNoType, type: typeVal)
                let field: ChatCorrectionField
                if isDateCorrection {
                    field = .date
                } else if isTypeCorrection {
                    field = .type
                } else if amountInfo.cents != nil && residualNoType.isEmpty {
                    field = .amount
                } else {
                    field = .general
                }
                let cleaned: String
                if field == .date || field == .amount {
                    cleaned = ""
                } else if field == .type {
                    cleaned = cleanFieldText(residualNoType)
                } else {
                    cleaned = residualNoType.isEmpty ? (dateMatch != nil ? "" : toVal) : residualNoType
                }
                return ChatCorrectionIntent(
                    field: field,
                    rawInput: trimmed,
                    cleanedText: cleaned,
                    replaceFrom: (isTypeCorrection || isDateCorrection || fromVal.isEmpty) ? nil : fromVal,
                    replaceTo: toVal,
                    extractedAmountCents: amountInfo.cents,
                    extractedType: typeVal,
                    extractedCategory: catVal,
                    extractedDate: dateMatch?.date
                )
            }
        }

        // 2) "把 X 改成 Y" / "将 X 改为 Y"
        if let groups = firstMatch(
            pattern: #"^(?:帮我|请)?[把将]\s*(.+?)\s*(?:改成|改为|换成|更正为|更正成|记成|记为|修改为)\s*(.+?)[。！!]?$"#,
            in: trimmed
        ), groups.count == 2 {
            let target = groups[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let newVal = cleanValue(groups[1])
            if !newVal.isEmpty {
                let field: ChatCorrectionField
                let replaceFrom: String?
                switch target {
                case "备注", "说明", "商品", "内容": field = .note; replaceFrom = nil
                case "商户", "商家", "店名", "店铺": field = .merchant; replaceFrom = nil
                case "分类", "类别": field = .category; replaceFrom = nil
                case "类型", "收支", "收支类型": field = .type; replaceFrom = nil
                case "时间", "日期", "账单时间", "账单日期", "发生时间", "哪天": field = .date; replaceFrom = nil
                case "金额", "价格", "钱数": field = .amount; replaceFrom = nil
                default: field = .general; replaceFrom = target
                }
                let dateMatch = RelativeDateParser.extract(from: newVal, referenceDate: referenceDate, preservingTimeFrom: timeBase)
                let valForNonDate = (field == .date || (field == .general && dateMatch != nil))
                    ? RelativeDateParser.stripDateExpressions(from: newVal, stripTrailingFillers: true)
                    : newVal
                let amountInfo = extractAmountAndResidual(from: valForNonDate)
                let typeVal = extractType(from: newVal)
                let residualNoType = field == .type ? stripTypeWords(from: amountInfo.residual, type: typeVal) : amountInfo.residual
                let resolvedField: ChatCorrectionField
                if field == .general && dateMatch != nil && amountInfo.cents == nil && typeVal == nil && residualNoType.isEmpty {
                    resolvedField = .date
                } else {
                    resolvedField = field
                }
                let catVal: String?
                if resolvedField == .category {
                    catVal = CategorySystem.normalize(newVal, type: typeVal)
                } else if resolvedField == .date {
                    catVal = nil
                } else {
                    catVal = explicitCategory(from: residualNoType.isEmpty ? amountInfo.residual : residualNoType, type: typeVal)
                }
                let rawCleaned: String
                if resolvedField == .amount || resolvedField == .date {
                    rawCleaned = ""
                } else if resolvedField == .type {
                    rawCleaned = residualNoType
                } else {
                    rawCleaned = amountInfo.residual.isEmpty ? (dateMatch != nil ? "" : newVal) : amountInfo.residual
                }
                return ChatCorrectionIntent(
                    field: resolvedField,
                    rawInput: trimmed,
                    cleanedText: cleanFieldText(rawCleaned),
                    replaceFrom: resolvedField == .date ? nil : replaceFrom,
                    replaceTo: newVal,
                    extractedAmountCents: amountInfo.cents,
                    extractedType: typeVal,
                    extractedCategory: catVal,
                    extractedDate: (resolvedField == .date || resolvedField == .general || resolvedField == .amount) ? dateMatch?.date : nil
                )
            }
        }

        // 3) Field-specific prefixes (e.g. "备注改成和朋友聚餐", "商户应该是沙县小吃", "时间改成周六")
        for (field, prefixes) in fieldPrefixes {
            for p in prefixes {
                if let range = trimmed.range(of: p) {
                    let prefixBefore = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    let allowedBefore = prefixBefore.isEmpty || leadingPhrases.contains(where: { prefixBefore.contains($0) }) || prefixBefore.count <= 4
                    if allowedBefore {
                        let rest = cleanValue(String(trimmed[range.upperBound...]))
                        guard !rest.isEmpty else { continue }
                        let dateMatch = RelativeDateParser.extract(from: rest, referenceDate: referenceDate, preservingTimeFrom: timeBase)
                        if field == .date && dateMatch == nil {
                            continue
                        }
                        let amountInfo = extractAmountAndResidual(from: field == .date ? RelativeDateParser.stripDateExpressions(from: rest, stripTrailingFillers: true) : rest)
                        let typeVal = extractType(from: rest)
                        let residualNoType = field == .type ? stripTypeWords(from: amountInfo.residual, type: typeVal) : amountInfo.residual
                        let catVal: String?
                        if field == .category {
                            catVal = CategorySystem.normalize(rest, type: typeVal)
                        } else if field == .type {
                            catVal = explicitCategory(from: residualNoType.isEmpty ? amountInfo.residual : residualNoType, type: typeVal)
                        } else {
                            catVal = nil
                        }
                        let rawCleaned: String
                        if field == .amount || field == .date {
                            rawCleaned = ""
                        } else if field == .type {
                            rawCleaned = residualNoType
                        } else {
                            rawCleaned = rest
                        }
                        return ChatCorrectionIntent(
                            field: field,
                            rawInput: trimmed,
                            cleanedText: cleanFieldText(rawCleaned),
                            replaceFrom: nil,
                            replaceTo: rest,
                            extractedAmountCents: amountInfo.cents,
                            extractedType: typeVal,
                            extractedCategory: catVal,
                            extractedDate: field == .date ? dateMatch?.date : nil
                        )
                    }
                }
            }
        }

        // 4) General correction trigger ("应该记录猪肝面", "记错了，午饭 25", "改成奶茶", "应该是周六花费", etc.)
        let hasTrigger = triggerKeywords.contains(where: { trimmed.contains($0) })
            || trimmed.hasPrefix("应该")
            || trimmed.hasPrefix("不对")
        if hasTrigger {
            let stripped = stripCorrectionPhrasing(trimmed)
            guard !stripped.isEmpty else { return nil }

            let dateMatch = RelativeDateParser.extract(from: stripped, referenceDate: referenceDate, preservingTimeFrom: timeBase)
            let strippedNoDate = dateMatch != nil
                ? RelativeDateParser.stripDateExpressions(from: stripped, stripTrailingFillers: true)
                : stripped

            let typeVal = extractType(from: strippedNoDate)
            let textWithoutType = stripTypeWords(from: strippedNoDate, type: typeVal)
            let amountInfo = extractAmountAndResidual(from: textWithoutType)
            let finalText: String
            if dateMatch != nil {
                finalText = cleanFieldText(RelativeDateParser.stripDateExpressions(from: amountInfo.residual, stripTrailingFillers: true))
            } else {
                finalText = cleanFieldText(amountInfo.residual)
            }
            let isPureDate = dateMatch != nil && amountInfo.cents == nil && typeVal == nil && finalText.isEmpty
            let catVal = isPureDate ? nil : explicitCategory(from: finalText.isEmpty ? strippedNoDate : finalText, type: typeVal)
            let field: ChatCorrectionField
            if isPureDate {
                field = .date
            } else if amountInfo.cents != nil && finalText.isEmpty {
                field = .amount
            } else if typeVal != nil && finalText.isEmpty {
                field = .type
            } else {
                field = .general
            }

            return ChatCorrectionIntent(
                field: field,
                rawInput: trimmed,
                cleanedText: finalText,
                replaceFrom: nil,
                replaceTo: finalText.isEmpty ? stripped : finalText,
                extractedAmountCents: amountInfo.cents,
                extractedType: typeVal,
                extractedCategory: catVal,
                extractedDate: dateMatch?.date
            )
        }

        // 5) Pure relative date follow-up right after a confirmation card (e.g. "周六", "上周五", "昨天", "12月20号", "周六花费")
        if let dateMatch = RelativeDateParser.extract(from: trimmed, referenceDate: referenceDate, preservingTimeFrom: timeBase) {
            let leftover = RelativeDateParser.stripDateExpressions(from: trimmed, stripTrailingFillers: true)
            let hasDigitsLeft = leftover.rangeOfCharacter(from: .decimalDigits) != nil
            if leftover.isEmpty && !hasDigitsLeft {
                return ChatCorrectionIntent(
                    field: .date,
                    rawInput: trimmed,
                    cleanedText: "",
                    replaceFrom: nil,
                    replaceTo: dateMatch.matchedText,
                    extractedAmountCents: nil,
                    extractedType: nil,
                    extractedCategory: nil,
                    extractedDate: dateMatch.date
                )
            }
        }

        return nil
    }

    /// Removes correction lead-in phrases recursively so none can leak into note/merchant.
    static func stripCorrectionPhrasing(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：:"))

        // Handle repeated prefixes like "记错了，应该记录猪肝面"
        var changed = true
        var guardCount = 0
        while changed && guardCount < 6 {
            changed = false
            guardCount += 1
            for phrase in leadingPhrases.sorted(by: { $0.count > $1.count }) {
                if s.hasPrefix(phrase) {
                    s = String(s.dropFirst(phrase.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：:的"))
                    changed = true
                    break
                }
            }
            for (_, prefixes) in fieldPrefixes {
                for p in prefixes.sorted(by: { $0.count > $1.count }) {
                    if s.hasPrefix(p) {
                        s = String(s.dropFirst(p.count))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：:"))
                        changed = true
                        break
                    }
                }
            }
        }
        // Strip trailing phrasing like "才对" / "吧"
        for suffix in ["才对", "才行", "才是", "吧", "啊", "呀", "。", "！", "!"] {
            if s.hasSuffix(suffix) && s.count > suffix.count {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    /// Hard sanitizer applied to ANY AI output field during correction turns.
    static func sanitizeField(_ value: String, fallbackRawInput: String? = nil) -> String {
        var s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw = fallbackRawInput?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty, s == raw {
            s = stripCorrectionPhrasing(s)
        } else if triggerKeywords.contains(where: { s.hasPrefix($0) }) || s.hasPrefix("应该") {
            s = stripCorrectionPhrasing(s)
        }
        // Never allow leftover "不是X是Y" wrapper
        if let groups = firstMatch(
            pattern: #"^不是\s*.+?\s*[，,]?\s*(?:而)?是\s*(.+?)[。！!]?$"#,
            in: s
        ), let onlyRight = groups.first {
            s = cleanValue(onlyRight)
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：: \t\r\n"))
    }

    /// Deterministically applies a detected correction onto the previous `ParsedBill`.
    /// Returns a clean updated bill AND a short human-readable summary of what changed.
    static func apply(intent: ChatCorrectionIntent, to previous: ParsedBill) -> (bill: ParsedBill, summary: String) {
        var updated = previous
        var changes: [String] = []

        if intent.field != .type, let newType = intent.extractedType, newType != updated.type {
            updated.type = newType
            updated.category = normalizeCategoryForTypeChange(
                updated.category,
                merchant: updated.merchant,
                product: updated.product,
                to: newType
            )
            changes.append("类型改为\(newType.rawValue)")
        }

        if let cents = intent.extractedAmountCents, cents > 0 {
            updated.amountCents = cents
            changes.append("金额改为 \(yuan(Double(cents) / 100.0))")
        }

        if let newDate = intent.extractedDate {
            updated.date = newDate
            changes.append("时间改为「\(shortDateTime(newDate))」")
        }

        switch intent.field {
        case .date:
            break

        case .note:
            let cleaned = sanitizeField(intent.cleanedText, fallbackRawInput: intent.rawInput)
            if !cleaned.isEmpty {
                updated.product = cleaned
                updated.paymentMethod = ""
                changes.append("备注改为「\(cleaned)」")
            }

        case .merchant:
            let cleaned = sanitizeField(intent.cleanedText, fallbackRawInput: intent.rawInput)
            if !cleaned.isEmpty {
                updated.merchant = cleaned
                changes.append("商户改为「\(cleaned)」")
            }

        case .category:
            if let cat = intent.extractedCategory, !cat.isEmpty {
                updated.category = CategorySystem.normalize(cat, type: updated.type)
                changes.append("分类改为「\(updated.category)」")
            }

        case .amount:
            break

        case .type:
            if let newType = intent.extractedType, newType != updated.type {
                updated.type = newType
                changes.append("类型改为\(newType.rawValue)")
            }
            if updated.type != previous.type {
                updated.category = normalizeCategoryForTypeChange(
                    updated.category,
                    merchant: updated.merchant,
                    product: updated.product,
                    to: updated.type
                )
            }
            if let cat = intent.extractedCategory, !cat.isEmpty {
                let normalizedCat = normalizeCategoryForTypeChange(
                    cat,
                    merchant: updated.merchant,
                    product: updated.product,
                    to: updated.type
                )
                if normalizedCat != updated.category {
                    updated.category = normalizedCat
                    changes.append("分类改为「\(updated.category)」")
                }
            }

        case .general:
            let cleaned = sanitizeField(intent.cleanedText, fallbackRawInput: intent.rawInput)
            if let from = intent.replaceFrom, !from.isEmpty, let toRaw = intent.replaceTo {
                let toClean = sanitizeField(toRaw, fallbackRawInput: intent.rawInput)
                if !toClean.isEmpty && intent.extractedAmountCents == nil {
                    var replaced = false
                    if updated.merchant.contains(from) {
                        updated.merchant = updated.merchant.replacingOccurrences(of: from, with: toClean)
                        replaced = true
                    }
                    if updated.product.contains(from) {
                        updated.product = updated.product.replacingOccurrences(of: from, with: toClean)
                        replaced = true
                    }
                    if updated.category == from || CategorySystem.normalize(from, type: updated.type) == updated.category {
                        let mappedCat = explicitCategory(from: toClean, type: updated.type)
                        if let mappedCat {
                            updated.category = mappedCat
                            replaced = true
                        }
                    }
                    if !replaced {
                        if !updated.merchant.isEmpty {
                            updated.merchant = toClean
                        } else {
                            updated.product = toClean
                        }
                    }
                    changes.append("已将「\(from)」改为「\(toClean)」")
                }
            } else if !cleaned.isEmpty {
                // If user only said a bare category name like "改成娱乐", update category cleanly.
                let allCatalogNames = CategorySystem.catalog(for: updated.type).map(\.name)
                if allCatalogNames.contains(cleaned) {
                    updated.category = cleaned
                    changes.append("分类改为「\(cleaned)」")
                } else {
                    updated.product = cleaned
                    if !updated.merchant.isEmpty && updated.merchant.count <= 12 && intent.extractedAmountCents == nil {
                        // Keep merchant clear or overwrite when correction clearly names what was bought
                        if CategorySystem.guessCategory(merchant: cleaned, text: "", type: updated.type) != "其他" {
                            updated.merchant = cleaned
                            updated.product = ""
                        }
                    } else if updated.merchant.isEmpty {
                        updated.merchant = cleaned
                        updated.product = ""
                    }
                    changes.append("内容改为「\(cleaned)」")
                }
            }

            if let cat = intent.extractedCategory, !cat.isEmpty, updated.category != cat {
                // Only auto-switch category when previous category was "其他" or correction names a clear category
                let guessed = CategorySystem.guessCategory(merchant: cleaned, text: cleaned, type: updated.type)
                if guessed != "其他" || updated.category == "其他" {
                    updated.category = cat
                    changes.append("分类改为「\(cat)」")
                }
            }
        }

        if updated.type != previous.type {
            updated.category = normalizeCategoryForTypeChange(
                updated.category,
                merchant: updated.merchant,
                product: updated.product,
                to: updated.type
            )
        } else {
            updated.category = CategorySystem.normalize(updated.category, type: updated.type)
        }
        if updated.category != previous.category && !changes.contains(where: { $0.hasPrefix("分类改为") }) {
            changes.append("分类改为「\(updated.category)」")
        }
        // Final belt-and-suspenders guard: make sure raw correction text never survives anywhere
        updated.merchant = sanitizeField(updated.merchant, fallbackRawInput: intent.rawInput)
        updated.product = sanitizeField(updated.product, fallbackRawInput: intent.rawInput)
        if updated.merchant == intent.rawInput { updated.merchant = "" }
        if updated.product == intent.rawInput { updated.product = "" }

        let summary = changes.isEmpty
            ? "已按你的纠正更新，请确认："
            : "已纠正（\(changes.joined(separator: "，"))），请确认："
        return (updated, summary)
    }

    // MARK: - Helpers

    /// Re-normalizes a category after switching `TxType`, ensuring a built-in category
    /// from the opposite type (e.g. "餐饮" on `.income` or "工资" on `.expense`) is never left behind.
    static func normalizeCategoryForTypeChange(
        _ category: String,
        merchant: String,
        product: String,
        to newType: TxType
    ) -> String {
        let normalized = CategorySystem.normalize(category, type: newType)
        let validNames = Set(CategorySystem.catalog(for: newType).map(\.name))
        if validNames.contains(normalized) {
            if normalized == "其他" {
                let guessed = CategorySystem.guessCategory(merchant: merchant, text: product, type: newType)
                if guessed != "其他" { return guessed }
            }
            return normalized
        }
        let oppositeType: TxType = newType == .expense ? .income : .expense
        let oppositeNames = Set(CategorySystem.catalog(for: oppositeType).map(\.name))
        if oppositeNames.contains(normalized) {
            return CategorySystem.guessCategory(merchant: merchant, text: product, type: newType)
        }
        return normalized
    }

    private static func stripTypeWords(from s: String, type: TxType?) -> String {
        guard let type else {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let words = type == .income ? ["收入"] : ["支出"]
        var out = s
        for w in words {
            out = out.replacingOccurrences(of: w, with: "")
        }
        return out
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：: \t\r\n"))
    }

    private static func cleanValue(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：:\"'“”‘’"))
    }

    private static func cleanFieldText(_ s: String) -> String {
        stripCorrectionPhrasing(s)
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!；;：:\"'“”‘’ "))
    }

    private static func extractType(from s: String) -> TxType? {
        if s.contains("收入") || s.contains("赚了") || s.contains("到账") || s.contains("退款") {
            return .income
        }
        if s.contains("支出") || s.contains("消费") || s.contains("花了") || s.contains("付了") {
            return .expense
        }
        return nil
    }

    private static func explicitCategory(from s: String, type: TxType? = nil) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let t = type ?? .expense
        let catalog = CategorySystem.catalog(for: t).map(\.name)
        if catalog.contains(trimmed) { return trimmed }
        let normalized = CategorySystem.normalize(trimmed, type: t)
        if catalog.contains(normalized) && normalized != "其他" { return normalized }
        let guessed = CategorySystem.guessCategory(merchant: trimmed, text: trimmed, type: t)
        return guessed == "其他" ? nil : guessed
    }

    private static func extractAmountAndResidual(from s: String) -> (cents: Int?, residual: String) {
        let patterns = [
            #"[¥￥]?\s*(\d{1,6}(?:\.\d{1,2})?)\s*(?:元|块(?:\s*\d{1,2}\s*毛?)?)"#,
            #"[¥￥]\s*(\d{1,6}(?:\.\d{1,2})?)"#,
            #"(?:^|[\s，,])(\d{1,6}(?:\.\d{1,2})?)(?:$|[\s，,])"#
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  m.numberOfRanges > 1,
                  let numRange = Range(m.range(at: 1), in: s),
                  let fullRange = Range(m.range(at: 0), in: s),
                  let val = Double(s[numRange]),
                  val > 0, val < 1_000_000 else { continue }
            var residual = s
            residual.replaceSubrange(fullRange, with: " ")
            residual = residual
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！!"))
            return (Int((val * 100).rounded()), residual)
        }
        return (nil, s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func firstMatch(pattern: String, in text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1 else {
            return nil
        }
        var out: [String] = []
        for idx in 1..<m.numberOfRanges {
            if let r = Range(m.range(at: idx), in: text) {
                out.append(String(text[r]))
            } else {
                out.append("")
            }
        }
        return out
    }
}
