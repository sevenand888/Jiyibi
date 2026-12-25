import Foundation
import Combine

// MARK: - Category Rule Learning & Pending Review Queue (0.6.0, CATEGORY-ANALYSIS.md + 15:10拍板)
// Rules come from explicit confirmation/edit or validated AI learning of confirmed samples.
// Local user rules ALWAYS take priority over AI (skip AI call when hit!).

enum CategoryMatchType: String, Codable, Sendable {
    case exact
    case contains
}

struct CategoryRule: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var pattern: String                // Normalized merchant/content keyword
    var matchType: CategoryMatchType = .contains
    var type: TxType = .expense
    var category: String
    var mealTimeSplit: Bool = false    // True for dining merchants: split by payment hour (早/午/晚)
    var isActive: Bool = true
    var replacedAt: Date? = nil
    var hitCount: Int = 0
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var origin: String? = nil
    var evidenceCount: Int? = nil
    var explanation: String? = nil
    var isDeleted: Bool? = nil
}

struct PresetCategoryCandidate: Identifiable, Equatable, Sendable {
    var id: String { "\(type.rawValue):\(keyword):\(category)" }
    let keyword: String
    let type: TxType
    let category: String
    let mealTimeSplit: Bool
    let wordBoundary: Bool

    init(_ keyword: String, type: TxType = .expense, category: String, mealTimeSplit: Bool = false, wordBoundary: Bool = false) {
        self.keyword = keyword
        self.type = type
        self.category = category
        self.mealTimeSplit = mealTimeSplit
        self.wordBoundary = wordBoundary
    }
}

enum CategoryResolveSource: String, Equatable, Sendable {
    case userRule
    case supermarketPolicy
    case presetHighConfidence
    case ambiguousCrossCategory
    case offHoursDining
    case repaymentWarning
    case misalignedSampleGuard
    case keywordFallback
    case unmatched
}

struct CategoryResolveResult: Equatable, Sendable {
    var category: String
    var source: CategoryResolveSource
    var confidence: String             // "high" | "low"
    var needsPendingReview: Bool
    var pendingReason: String
    var matchedRuleId: UUID?
    var matchedPattern: String
    var blocksRuleLearning: Bool
}

enum CategoryResolver {
    // 2026-12-21 15:10 拍板：奥乐齐、盒马等超市一律记「购物」，不进待确认
    static let supermarketKeywords: [String] = [
        "奥乐齐", "奥了七", "ALDI", "盒马", "山姆", "开市客", "Costco",
        "大润发", "永辉", "沃尔玛", "胖东来", "麦德龙", "物美", "联华", "家乐福"
    ]

    // 平台名绝不生成商户规则，必须看订单内容
    static let platformNames: [String] = [
        "美团生活费", "美团商家", "美团外卖", "美团平台", "美团",
        "抖音生活服务商家", "抖音商家", "抖音支付", "抖音",
        "饿了么商家", "饿了么",
        "淘宝商家", "淘宝", "天猫商家", "天猫",
        "京东商家", "京东支付", "京东",
        "拼多多商家", "拼多多", "快手商家",
        "支付宝", "微信支付", "微信", "财付通", "云闪付"
    ]

    // 明显错位样本（用户 手动记错，禁止学规则）
    static let blockedMisalignedKeywords: [String] = [
        "支付宝学生认证", "iphone签名证书", "签名证书", "示例错位商户"
    ]

    // 还款类提醒（不建状态机，仅提示防重复计支出）
    static let repaymentKeywords: [String] = [
        "美团月付", "花呗还款", "信用卡还款", "白条还款", "借呗还款", "分期还款"
    ]

    // 同名跨类 / 甜品待确认
    static let ambiguousKeywords: [(keyword: String, defaultCat: String, reason: String)] = [
        ("云龙", "烟酒", "同名跨类（历史在烟酒/购物出现），请确认"),
        ("dq冰激淋", "零食", "冰激淋/甜品归零食还是餐饮，请确认"),
        ("冰激淋", "零食", "冰激淋/甜品归零食还是餐饮，请确认"),
        ("冰淇淋", "零食", "冰激淋/甜品归零食还是餐饮，请确认"),
        ("甜品", "零食", "甜品归零食还是餐饮，请确认")
    ]

    // 按 CATEGORY-ANALYSIS.md 预置高置信候选（只读参考，不自动写入 userRules）
    static let presetCandidates: [PresetCategoryCandidate] = [
        // 零食
        PresetCategoryCandidate("好想来", category: "零食"),
        // 餐饮商户（统一按时间分早/午/晚餐）
        PresetCategoryCandidate("华莱士", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("海底捞", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("达美乐", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("麻辣烫", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("火锅", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("猪脚饭", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("卤肉饭", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("烤鸭", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("胖哥俩", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("虾滑", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("变蛋", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("沙县", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("兰州拉面", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("猪肝面", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("黄焖鸡", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("麦当劳", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("肯德基", category: "餐饮", mealTimeSplit: true),
        PresetCategoryCandidate("盒饭", category: "餐饮", mealTimeSplit: true),
        // 交通
        PresetCategoryCandidate("地铁", category: "交通·地铁"),
        PresetCategoryCandidate("记次卡", category: "交通·地铁"),
        PresetCategoryCandidate("乘车码", category: "交通·地铁"),
        PresetCategoryCandidate("电动车充电", category: "交通·充电"),
        PresetCategoryCandidate("充电桩", category: "交通·充电"),
        PresetCategoryCandidate("小哈换电", category: "交通·充电"),
        PresetCategoryCandidate("云快充", category: "交通·充电"),
        PresetCategoryCandidate("打车", category: "交通"),
        PresetCategoryCandidate("滴滴", category: "交通"),
        PresetCategoryCandidate("高德打车", category: "交通"),
        PresetCategoryCandidate("花小猪", category: "交通"),
        // 烟酒
        PresetCategoryCandidate("泰山心悦", category: "烟酒"),
        PresetCategoryCandidate("电子烟", category: "烟酒"),
        // 数码 & 服饰
        PresetCategoryCandidate("手机壳", category: "购物·数码"),
        PresetCategoryCandidate("表带", category: "购物·数码"),
        PresetCategoryCandidate("typec", category: "购物·数码"),
        PresetCategoryCandidate("type-c", category: "购物·数码"),
        PresetCategoryCandidate("iphone", category: "购物·数码"),
        PresetCategoryCandidate("北面", category: "购物·服饰"),
        // AI
        PresetCategoryCandidate("deepseek", category: "AI"),
        PresetCategoryCandidate("ds", category: "AI", wordBoundary: true),
        PresetCategoryCandidate("ai订阅", category: "AI"),
        PresetCategoryCandidate("openai", category: "AI"),
        PresetCategoryCandidate("chatgpt", category: "AI"),
        PresetCategoryCandidate("claude", category: "AI"),
        PresetCategoryCandidate("gemini", category: "AI"),
        // 宠物（疫苗/医保/绝育全归宠物不归医疗）
        PresetCategoryCandidate("宠物医保", category: "宠物"),
        PresetCategoryCandidate("猫粮", category: "宠物"),
        PresetCategoryCandidate("狗粮", category: "宠物"),
        PresetCategoryCandidate("猫砂", category: "宠物"),
        PresetCategoryCandidate("疫苗", category: "宠物"),
        PresetCategoryCandidate("绝育", category: "宠物"),
        PresetCategoryCandidate("猫", category: "宠物"),
        // 学习·考试 / 日常·理发 / 日常·电费
        PresetCategoryCandidate("cka", category: "学习·考试"),
        PresetCategoryCandidate("考试费", category: "学习·考试"),
        PresetCategoryCandidate("剪头", category: "日常·理发"),
        PresetCategoryCandidate("理发", category: "日常·理发"),
        PresetCategoryCandidate("水电费", category: "日常·电费"),
        PresetCategoryCandidate("电费", category: "日常·电费"),
        // 收入
        PresetCategoryCandidate("工资", type: .income, category: "工资"),
        PresetCategoryCandidate("公积金提取", type: .income, category: "工资"),
    ]

    static func cleanPattern(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedMatchText(_ raw: String) -> String {
        raw.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func isPlatformName(_ raw: String) -> Bool {
        let s = cleanPattern(raw).lowercased()
        guard !s.isEmpty else { return false }
        return platformNames.contains { s == $0.lowercased() || (s.hasPrefix($0.lowercased()) && s.count <= $0.count + 2) }
    }

    static func isBlockedMisalignedSample(_ hay: String) -> Bool {
        let lower = hay.lowercased()
        return blockedMisalignedKeywords.contains { lower.contains($0.lowercased()) }
    }

    static func isBlockedFromRuleLearning(merchant: String, content: String = "") -> Bool {
        let m = cleanPattern(merchant)
        if m.isEmpty || ["消费", "付款", "支付", "买了", "花了", "支出", "收入", "购物"].contains(normalizedMatchText(m)) {
            return true
        }
        if isPlatformName(m) {
            return true
        }
        if isBlockedMisalignedSample("\(m) \(content)") {
            return true
        }
        if repaymentKeywords.contains(where: { m.localizedCaseInsensitiveContains($0) }) {
            return true
        }
        return false
    }

    /// Time-based meal splitter per 2026-12-21 15:10 拍板:
    /// 11–14 午餐, 17–21 晚餐, 早于 10 早餐; 其余默认最近餐次并进待确认.
    static func mealCategory(for date: Date) -> (category: String, confident: Bool, reason: String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let hour = cal.component(.hour, from: date)
        if hour >= 11 && hour <= 14 {
            return ("餐饮·午餐", true, "")
        }
        if hour >= 17 && hour <= 21 {
            return ("餐饮·晚餐", true, "")
        }
        if hour < 10 && hour >= 5 {
            return ("餐饮·早餐", true, "")
        }
        if hour == 10 {
            return ("餐饮·午餐", false, "10 点时段处于早/午餐之间，请确认餐次")
        }
        if hour == 15 {
            return ("餐饮·午餐", false, "15 点时段非正餐时间，请确认餐次")
        }
        if hour == 16 {
            return ("餐饮·晚餐", false, "16 点时段非正餐时间，请确认餐次")
        }
        // 22:00..04:59
        return ("餐饮·晚餐", false, "深夜时段餐饮，请确认是否归零食/烟酒或晚餐")
    }

    static func isDiningCategory(_ category: String) -> Bool {
        ["餐饮", "餐饮·早餐", "餐饮·午餐", "餐饮·晚餐"].contains(category)
    }

    /// Returns the effective target text used for matching (if merchant is a platform name, inspects product/note).
    static func effectiveSearchTarget(merchant: String, product: String, note: String) -> (primaryMerchant: String, content: String, merchantIsPlatform: Bool) {
        let m = cleanPattern(merchant)
        let isPlat = isPlatformName(m)
        let content = [product, note].map(cleanPattern).filter { !$0.isEmpty }.joined(separator: " ")
        return (isPlat ? "" : m, content, isPlat)
    }

    static func resolve(
        merchant: String,
        product: String,
        note: String,
        platform: String = "",
        rawPlatformCategory: String = "",
        type: TxType,
        date: Date,
        userRules: [CategoryRule]
    ) -> CategoryResolveResult {
        let target = effectiveSearchTarget(merchant: merchant, product: product, note: note)
        let hay = [target.primaryMerchant, target.content, rawPlatformCategory]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let learnBlocked = isBlockedFromRuleLearning(merchant: target.primaryMerchant, content: target.content)

        // 0) Repayment guard (no state machine; warn in pending queue)
        if type == .expense, repaymentKeywords.contains(where: { hay.localizedCaseInsensitiveContains($0) }) {
            return CategoryResolveResult(
                category: "其他",
                source: .repaymentWarning,
                confidence: "low",
                needsPendingReview: true,
                pendingReason: "疑似还款记录，注意勿重复计支出",
                matchedRuleId: nil,
                matchedPattern: "",
                blocksRuleLearning: true
            )
        }

        // 0b) Known misaligned manual-mistake samples: NEVER learn rules, suggest safe category + pending
        if isBlockedMisalignedSample(hay) {
            let lower = hay.lowercased()
            let suggested: String
            if lower.contains("学生认证") {
                suggested = type == .income ? "其他" : "其他"
            } else if lower.contains("签名证书") {
                suggested = "软件"
            } else {
                suggested = "AI"
            }
            return CategoryResolveResult(
                category: suggested,
                source: .misalignedSampleGuard,
                confidence: "low",
                needsPendingReview: true,
                pendingReason: "历史易错位样本，已禁学规则，请手动确认",
                matchedRuleId: nil,
                matchedPattern: "",
                blocksRuleLearning: true
            )
        }

        // 1) Explicit user rules precede learned rules; newest first within each source.
        let activeRules = userRules
            .filter { $0.isActive && $0.isDeleted != true && $0.type == type }
            .sorted {
                if ($0.origin == "ai") != ($1.origin == "ai") { return $0.origin != "ai" }
                return $0.updatedAt > $1.updatedAt
            }
        for rule in activeRules {
            let pat = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pat.isEmpty else { continue }
            let hit: Bool
            switch rule.matchType {
            case .exact:
                hit = normalizedMatchText(target.primaryMerchant) == normalizedMatchText(pat)
                    || (target.primaryMerchant.isEmpty && normalizedMatchText(target.content) == normalizedMatchText(pat))
            case .contains:
                hit = normalizedMatchText(target.primaryMerchant).contains(normalizedMatchText(pat))
                    || normalizedMatchText(target.content).contains(normalizedMatchText(pat))
            }
            if hit {
                if rule.mealTimeSplit && isDiningCategory(rule.category) && type == .expense {
                    let meal = mealCategory(for: date)
                    return CategoryResolveResult(
                        category: meal.category,
                        source: .userRule,
                        confidence: meal.confident ? "high" : "low",
                        needsPendingReview: !meal.confident,
                        pendingReason: meal.reason,
                        matchedRuleId: rule.id,
                        matchedPattern: pat,
                        blocksRuleLearning: learnBlocked
                    )
                }
                return CategoryResolveResult(
                    category: CategorySystem.normalize(rule.category, type: type),
                    source: .userRule,
                    confidence: "high",
                    needsPendingReview: false,
                    pendingReason: "",
                    matchedRuleId: rule.id,
                    matchedPattern: pat,
                    blocksRuleLearning: learnBlocked
                )
            }
        }

        // 2) 超市（奥乐齐、盒马等）一律记购物、不进待确认
        if type == .expense, let superHit = supermarketKeywords.first(where: { hay.localizedCaseInsensitiveContains($0) }) {
            return CategoryResolveResult(
                category: "购物",
                source: .supermarketPolicy,
                confidence: "high",
                needsPendingReview: false,
                pendingReason: "",
                matchedRuleId: nil,
                matchedPattern: superHit,
                blocksRuleLearning: false
            )
        }

        // 3) Cross-category ambiguous merchants & desserts -> pending queue
        if type == .expense {
            for amb in ambiguousKeywords where hay.localizedCaseInsensitiveContains(amb.keyword) {
                return CategoryResolveResult(
                    category: amb.defaultCat,
                    source: .ambiguousCrossCategory,
                    confidence: "low",
                    needsPendingReview: true,
                    pendingReason: amb.reason,
                    matchedRuleId: nil,
                    matchedPattern: amb.keyword,
                    blocksRuleLearning: learnBlocked
                )
            }
        }

        // 4) Built-in high-confidence preset candidates (CATEGORY-ANALYSIS.md)
        for preset in presetCandidates where preset.type == type {
            let matched = preset.wordBoundary
                ? matchesWordBoundary(preset.keyword, in: hay)
                : hay.localizedCaseInsensitiveContains(preset.keyword)
            guard matched else { continue }
            if preset.mealTimeSplit && type == .expense {
                let meal = mealCategory(for: date)
                return CategoryResolveResult(
                    category: meal.category,
                    source: meal.confident ? .presetHighConfidence : .offHoursDining,
                    confidence: meal.confident ? "high" : "low",
                    needsPendingReview: !meal.confident,
                    pendingReason: meal.reason,
                    matchedRuleId: nil,
                    matchedPattern: preset.keyword,
                    blocksRuleLearning: learnBlocked
                )
            }
            return CategoryResolveResult(
                category: preset.category,
                source: .presetHighConfidence,
                confidence: "high",
                needsPendingReview: false,
                pendingReason: "",
                matchedRuleId: nil,
                matchedPattern: preset.keyword,
                blocksRuleLearning: learnBlocked
            )
        }

        // 5) Fallback keyword match (low confidence -> still suggests category, asks confirmation!)
        let kwCat = CategorySystem.fallbackKeywordGuess(
            merchant: target.primaryMerchant,
            text: target.content,
            rawPlatformCategory: rawPlatformCategory,
            type: type
        )
        if kwCat != "其他" {
            return CategoryResolveResult(
                category: kwCat,
                source: .keywordFallback,
                confidence: "low",
                needsPendingReview: true,
                pendingReason: target.merchantIsPlatform ? "平台订单，按内容预猜分类，请确认" : "新商户，请确认分类",
                matchedRuleId: nil,
                matchedPattern: "",
                blocksRuleLearning: learnBlocked
            )
        }

        return CategoryResolveResult(
            category: "其他",
            source: .unmatched,
            confidence: "low",
            needsPendingReview: true,
            pendingReason: target.merchantIsPlatform ? "平台订单无明确分类，请确认" : "新商户未命中规则，请确认",
            matchedRuleId: nil,
            matchedPattern: "",
            blocksRuleLearning: learnBlocked
        )
    }

    private static func matchesWordBoundary(_ kw: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: kw)
        let pattern = "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

// MARK: - User-Confirmed Local Rule Store

final class CategoryRuleStore: ObservableObject {
    static let shared = CategoryRuleStore()

    private let snapshotLock = NSLock()
    private var _snapshot: [CategoryRule] = []

    @Published private(set) var rules: [CategoryRule] = [] {
        didSet {
            snapshotLock.lock()
            _snapshot = rules
            snapshotLock.unlock()
        }
    }
    @Published private(set) var persistenceError: String?
    private var loadBlocked = false
    private let writer: (Data, URL) throws -> Void

    /// Thread-safe snapshot for background AI parsing (never reads unlocked ObservableObject array).
    func activeRulesSnapshot() -> [CategoryRule] {
        snapshotLock.lock()
        let copy = _snapshot
        snapshotLock.unlock()
        return copy.filter { $0.isActive && $0.isDeleted != true }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var activeRules: [CategoryRule] {
        activeRulesSnapshot()
    }

    var supersededRules: [CategoryRule] {
        rules.filter { !$0.isActive && $0.isDeleted != true }.sorted { ($0.replacedAt ?? $0.updatedAt) > ($1.replacedAt ?? $1.updatedAt) }
    }

    private let storageURL: URL?

    private var fileURL: URL {
        if let storageURL { return storageURL }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("category_rules.json")
    }

    init(fileURL: URL? = nil, writer: @escaping (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }) {
        storageURL = fileURL
        self.writer = writer
        do {
            let decoded = try JSONDecoder().decode([CategoryRule].self, from: Data(contentsOf: self.fileURL))
            rules = decoded
            _snapshot = decoded
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        } catch {
            loadBlocked = true
            persistenceError = "分类规则读取失败，请恢复规则文件后重新打开 App"
        }
    }

    @discardableResult
    private func commit(_ candidate: [CategoryRule]) -> Bool {
        guard !loadBlocked else { return false }
        do {
            try writer(JSONEncoder().encode(candidate), fileURL)
            rules = candidate
            persistenceError = nil
            return true
        } catch {
            persistenceError = "分类规则保存失败，请重试"
            return false
        }
    }

    func recordHit(ruleId: UUID) {
        let apply = { [weak self] in
            guard let self, let idx = self.rules.firstIndex(where: { $0.id == ruleId }) else { return }
            var updated = self.rules
            updated[idx].hitCount += 1
            self.commit(updated)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Creates or updates a user-confirmed rule ONLY when called from an explicit user confirmation/edit.
    /// Rejects platform names and misaligned blocked samples. Supersedes older conflicting rules visibly.
    @discardableResult
    func confirmRule(merchant: String, content: String = "", type: TxType, category: String, matchType: CategoryMatchType = .contains) -> CategoryRule? {
        let cleanedMerchant = CategoryResolver.cleanPattern(merchant)
        guard !CategoryResolver.isBlockedFromRuleLearning(merchant: cleanedMerchant, content: content) else {
            return nil
        }
        let normCat = CategorySystem.normalize(category, type: type)
        guard !normCat.isEmpty, normCat != "其他" else { return nil }

        let now = Date()
        let mealSplit = type == .expense && CategoryResolver.isDiningCategory(normCat)
        let storedCategory = mealSplit ? "餐饮" : normCat

        var updated = rules
        // Mark any older conflicting active rule for the same merchant+type as superseded (visible in Settings!).
        for i in updated.indices {
            if updated[i].isActive
                && updated[i].type == type
                && CategoryResolver.normalizedMatchText(updated[i].pattern) == CategoryResolver.normalizedMatchText(cleanedMerchant) {
                updated[i].isActive = false
                updated[i].replacedAt = now
            }
        }
        let rule = CategoryRule(
            pattern: cleanedMerchant,
            matchType: matchType,
            type: type,
            category: storedCategory,
            mealTimeSplit: mealSplit,
            isActive: true,
            replacedAt: nil,
            hitCount: 0,
            createdAt: now,
            updatedAt: now,
            origin: "user"
        )
        updated.insert(rule, at: 0)
        return commit(updated) ? rule : nil
    }

    func updateRuleCategory(id: UUID, category: String, mealTimeSplit: Bool? = nil) {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        var updated = rules
        updated[idx].category = CategorySystem.normalize(category, type: updated[idx].type)
        if let mealTimeSplit { updated[idx].mealTimeSplit = mealTimeSplit }
        updated[idx].updatedAt = Date()
        commit(updated)
    }

    @discardableResult
    func acceptLearned(_ proposal: LearnedCategoryProposal, type: TxType, evidenceCount: Int) -> Bool {
        guard evidenceCount >= 2, !CategoryResolver.isBlockedFromRuleLearning(merchant: proposal.pattern),
              proposal.confidence >= 0.95 else { return false }
        // User-confirmed rules always win over automatic learning.
        guard !rules.contains(where: { $0.isActive && $0.type == type && $0.pattern.caseInsensitiveCompare(proposal.pattern) == .orderedSame && $0.origin != "ai" }) else { return false }
        guard !rules.contains(where: { $0.type == type && $0.pattern.caseInsensitiveCompare(proposal.pattern) == .orderedSame && !$0.isActive && $0.origin == "ai" }) else { return false }
        var updated = rules
        updated.removeAll { $0.origin == "ai" && $0.type == type && CategoryResolver.normalizedMatchText($0.pattern) == CategoryResolver.normalizedMatchText(proposal.pattern) }
        updated.insert(CategoryRule(pattern: proposal.pattern, matchType: proposal.matchType, type: type,
            category: proposal.category, mealTimeSplit: type == .expense && CategoryResolver.isDiningCategory(proposal.category),
            origin: "ai", evidenceCount: evidenceCount, explanation: proposal.reason), at: 0)
        return commit(updated)
    }

    func setActive(id: UUID, active: Bool) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules[index].isDeleted != true else { return }
        var updated = rules
        if active {
            for other in updated.indices where other != index && updated[other].type == updated[index].type && updated[other].pattern == updated[index].pattern {
                updated[other].isActive = false
            }
        }
        updated[index].isActive = active
        updated[index].updatedAt = Date()
        commit(updated)
    }

    func delete(id: UUID) {
        var updated = rules
        if let index = updated.firstIndex(where: { $0.id == id }), updated[index].origin == "ai" {
            updated[index].isActive = false
            updated[index].replacedAt = Date()
            updated[index].isDeleted = true
        } else { updated.removeAll { $0.id == id } }
        commit(updated)
    }

}

// MARK: - Unified Pending Confirmation Queue (Classification + XiaoEr Context + Missed Expense)

enum PendingReviewKind: String, Codable, Sendable {
    case classification
    case productPending   // 商品未识别到，大字暂用商户名占位，待人工改商品名
    case screenshotPendingConfirm // AI 图片解析成功，准确结果待人工确认后才入账（build 28 流程定版）
    case screenshotParseFailed // 截图 AI 解析失败/不支持图片/省钱模式 OCR 兜底/达上限，保留 OCR 原文供核对或重试
    case historicalOther
    case xiaoerContextNote
    case xiaoerMissedExpense
}

struct PendingReviewItem: Identifiable, Codable, Equatable, Sendable {
    var id: String                       // Deterministic ID prevents duplicates across scans/syncs
    var kind: PendingReviewKind
    var txId: UUID? = nil                // Linked LedgerStore Tx for classification/historical/context
    var dayKey: String
    var eventTime: Date
    var txType: TxType = .expense
    var amountCents: Int = 0
    var merchant: String = ""
    var note: String = ""
    var suggestedCategory: String = "其他"
    var suggestedNote: String = ""
    var reason: String = ""
    var sourceType: String = ""          // "footprint" | "xiaoer_transcript_unattributed" | ""
    var attributionVerified: Bool = true
    var attributionWarning: String = ""
    var evidenceSnippet: String = ""
    var blocksRuleLearning: Bool = false
    var serverCandidateId: String? = nil
    var queueJobId: UUID? = nil          // Linked ScreenshotJob id for retry / idempotent close
    var ocrText: String? = nil           // Preserved raw OCR text for manual review (never logged)
    var lastOutcome: String? = nil       // Redacted failure outcome token
    var platform: String? = nil          // Optional payment platform from AI image parse
    var paymentMethod: String? = nil     // Optional payment method from AI image parse
    var isOCRFallback: Bool? = nil       // True when populated via local OCR fallback
    var isImageUnsupported: Bool? = nil  // True when model explicitly rejected image/multimodal input
    var productNeedsReview: Bool? = nil  // True when AI could not identify concrete product
    var createdAt: Date = Date()
}

final class PendingReviewStore: ObservableObject {
    static let shared = PendingReviewStore()

    /// Disabled by default: Xiaoer audio recording is inaccurate;
    /// do not link Xiaoer recordings to bills. Flip back to true to recover.
    static let xiaoerBillCandidatesEnabled = false

    static func isXiaoerBillCandidate(_ kind: PendingReviewKind) -> Bool {
        kind == .xiaoerContextNote || kind == .xiaoerMissedExpense
    }

    @Published private(set) var items: [PendingReviewItem] = []
    @Published private(set) var persistenceError: String?
    private var loaded = false
    private let reader: (URL) throws -> Data
    private let writer: (Data, URL) throws -> Void

    var classificationItems: [PendingReviewItem] {
        items.filter { $0.kind == .classification || $0.kind == .historicalOther }
            .sorted { $0.eventTime > $1.eventTime }
    }

    var productPendingItems: [PendingReviewItem] {
        items.filter { $0.kind == .productPending }
            .sorted { $0.eventTime > $1.eventTime }
    }

    var screenshotConfirmItems: [PendingReviewItem] {
        items.filter { $0.kind == .screenshotPendingConfirm }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var screenshotFailedItems: [PendingReviewItem] {
        items.filter { $0.kind == .screenshotParseFailed }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var contextNoteItems: [PendingReviewItem] {
        guard Self.xiaoerBillCandidatesEnabled else { return [] }
        return items.filter { $0.kind == .xiaoerContextNote }
            .sorted { $0.eventTime > $1.eventTime }
    }

    var missedExpenseItems: [PendingReviewItem] {
        guard Self.xiaoerBillCandidatesEnabled else { return [] }
        return items.filter { $0.kind == .xiaoerMissedExpense }
            .sorted { $0.eventTime > $1.eventTime }
    }

    var totalCount: Int {
        if Self.xiaoerBillCandidatesEnabled { return items.count }
        return items.filter { !Self.isXiaoerBillCandidate($0.kind) }.count
    }

    /// Concise banner title matching the user's spec ("N 笔待确认分类 ›" when classification-only).
    var bannerText: String {
        let cls = classificationItems.count
        let prod = productPendingItems.count
        let scrOk = screenshotConfirmItems.count
        let scrFail = screenshotFailedItems.count
        let scr = scrOk + scrFail
        let ctx = contextNoteItems.count
        let mis = missedExpenseItems.count
        if cls > 0 && prod == 0 && scr == 0 && ctx == 0 && mis == 0 {
            return "\(cls) 笔待确认分类"
        }
        if prod > 0 && cls == 0 && scr == 0 && ctx == 0 && mis == 0 {
            return "\(prod) 笔商品待确认"
        }
        if scr > 0 && cls == 0 && prod == 0 && ctx == 0 && mis == 0 {
            if scrOk > 0 && scrFail == 0 {
                return "\(scrOk) 笔截图已识别待确认"
            }
            return "\(scr) 笔截图待确认"
        }
        var parts: [String] = []
        if scr > 0 { parts.append("截图 \(scr)") }
        if cls > 0 { parts.append("分类 \(cls)") }
        if prod > 0 { parts.append("商品 \(prod)") }
        if ctx > 0 { parts.append("备注 \(ctx)") }
        if mis > 0 { parts.append("漏记 \(mis)") }
        return "\(totalCount) 项待确认 · \(parts.joined(separator: " / "))"
    }

    private let storageURLOverride: URL?

    private var fileURL: URL {
        if let storageURLOverride {
            try? FileManager.default.createDirectory(at: storageURLOverride.deletingLastPathComponent(), withIntermediateDirectories: true)
            return storageURLOverride
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pending_reviews.json")
    }

    init(storageURL: URL? = nil,
         reader: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
         writer: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        self.storageURLOverride = storageURL
        self.reader = reader
        self.writer = writer
        _ = reload()
    }

    @discardableResult
    func reload() -> Bool {
        do {
            items = try JSONDecoder().decode([PendingReviewItem].self, from: reader(fileURL))
            loaded = true
            persistenceError = nil
            if !Self.xiaoerBillCandidatesEnabled { _ = purgeXiaoerBillCandidates() }
            return true
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoSuchFileError {
                items = []
                loaded = true
                persistenceError = nil
                return true
            }
            loaded = false
            persistenceError = "待确认队列读取失败，请恢复原文件或解锁设备后重试"
            return false
        }
    }

    func dismissPersistenceError() { persistenceError = nil }

    private func ensureLoaded() -> Bool { loaded || reload() }

    @discardableResult
    private func commit(_ candidate: [PendingReviewItem]) -> Bool {
        guard loaded else { return false }
        do {
            let data = try JSONEncoder().encode(candidate)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writer(data, fileURL)
            items = candidate
            persistenceError = nil
            return true
        } catch {
            persistenceError = "待确认队列保存失败，请重试"
            return false
        }
    }

    @discardableResult
    func enqueue(_ item: PendingReviewItem) -> Bool {
        guard ensureLoaded() else { return false }
        if !Self.xiaoerBillCandidatesEnabled && (Self.isXiaoerBillCandidate(item.kind) || item.serverCandidateId != nil) {
            return false
        }
        if items.contains(where: { $0.id == item.id }) { return true }
        return commit([item] + items)
    }

    @discardableResult
    func purgeXiaoerBillCandidates() -> Bool {
        guard ensureLoaded() else { return false }
        var candidate = items
        guard candidate.contains(where: { Self.isXiaoerBillCandidate($0.kind) || $0.serverCandidateId != nil }) else {
            return true
        }
        candidate.removeAll { Self.isXiaoerBillCandidate($0.kind) || $0.serverCandidateId != nil }
        return commit(candidate)
    }

    @discardableResult
    func enqueueClassification(tx: Tx, suggestedCategory: String, reason: String, blocksRuleLearning: Bool = false) -> Bool {
        guard ensureLoaded() else { return false }
        let id = "cls:\(tx.id.uuidString.lowercased())"
        guard !items.contains(where: { $0.id == id }) else { return true }
        let dayKey = DiaryCalendar.calendarDayKey(for: tx.date)
        return enqueue(PendingReviewItem(
            id: id,
            kind: .classification,
            txId: tx.id,
            dayKey: dayKey,
            eventTime: tx.date,
            txType: tx.type,
            amountCents: tx.amountCents,
            merchant: tx.merchant,
            note: tx.note,
            suggestedCategory: CategorySystem.normalize(suggestedCategory, type: tx.type),
            reason: reason,
            attributionVerified: true,
            blocksRuleLearning: blocksRuleLearning || CategoryResolver.isBlockedFromRuleLearning(merchant: tx.merchant, content: tx.note)
        ))
    }

    /// 商品未识别到（大字暂用商户名占位）→ 进待确认队列人工改商品名
    @discardableResult
    func enqueueProductPending(tx: Tx) -> Bool {
        guard ensureLoaded() else { return false }
        let id = "prod:\(tx.id.uuidString.lowercased())"
        guard !items.contains(where: { $0.id == id }) else { return true }
        return enqueue(PendingReviewItem(
            id: id,
            kind: .productPending,
            txId: tx.id,
            dayKey: DiaryCalendar.calendarDayKey(for: tx.date),
            eventTime: tx.date,
            txType: tx.type,
            amountCents: tx.amountCents,
            merchant: tx.merchant,
            note: tx.note,
            suggestedCategory: tx.category,
            reason: "商品没识别到，大字暂用商户名占位，请改成实际商品",
            attributionVerified: true,
            blocksRuleLearning: true
        ))
    }

    /// AI 图片解析成功（准确结果）→ 进待确认队列，必须经人确认后才入账（build 28 流程定版）。
    @discardableResult
    func enqueueScreenshotPendingConfirm(
        jobId: UUID,
        bill: ParsedBill,
        lastOutcome: String = "ai_ok"
    ) -> String {
        guard ensureLoaded() else { return "" }
        var candidate = items
        let id = "scrok:\(jobId.uuidString.lowercased())"
        let failId = "scr:\(jobId.uuidString.lowercased())"
        candidate.removeAll { $0.id == failId }
        let noteHint: String
        if bill.productNeedsReview {
            noteHint = "商品没识别到，请确认或补充商品名"
        } else if bill.needsPendingReview && !bill.matchedUserRule {
            noteHint = bill.pendingReason.isEmpty ? "请核对分类后确认入账" : bill.pendingReason
        } else {
            noteHint = ""
        }
        let item = PendingReviewItem(
            id: id,
            kind: .screenshotPendingConfirm,
            txId: nil,
            dayKey: DiaryCalendar.calendarDayKey(for: bill.date),
            eventTime: bill.date,
            txType: bill.type,
            amountCents: bill.amountCents ?? 0,
            merchant: bill.merchant,
            note: bill.product,
            suggestedCategory: CategorySystem.normalize(bill.category, type: bill.type),
            reason: noteHint,
            sourceType: "screenshot_ai_image",
            attributionVerified: true,
            blocksRuleLearning: bill.blocksRuleLearning,
            queueJobId: jobId,
            ocrText: nil,
            lastOutcome: lastOutcome,
            platform: bill.platform.isEmpty ? nil : bill.platform,
            paymentMethod: bill.paymentMethod.isEmpty ? nil : bill.paymentMethod,
            isOCRFallback: false,
            isImageUnsupported: false,
            productNeedsReview: bill.productNeedsReview
        )
        if let idx = candidate.firstIndex(where: { $0.id == id }) {
            candidate[idx] = item
        } else {
            candidate.insert(item, at: 0)
        }
        return commit(candidate) ? id : ""
    }

    /// 截图 AI 解析失败/不支持图片/省钱模式 OCR 兜底/达重试上限 → 进待确认队列，保留 OCR 原文与本地预填草稿，绝不丢线索。
    @discardableResult
    func enqueueScreenshotFailure(
        jobId: UUID,
        ocrText: String,
        draft: ParsedBill,
        reason: String,
        lastOutcome: String,
        isOCRFallback: Bool = true,
        isImageUnsupported: Bool = false
    ) -> String {
        guard ensureLoaded() else { return "" }
        var candidate = items
        let id = "scr:\(jobId.uuidString.lowercased())"
        let item = PendingReviewItem(
            id: id,
            kind: .screenshotParseFailed,
            txId: nil,
            dayKey: DiaryCalendar.calendarDayKey(for: draft.date),
            eventTime: draft.date,
            txType: draft.type,
            amountCents: draft.amountCents ?? 0,
            merchant: draft.merchant,
            note: draft.product,
            suggestedCategory: CategorySystem.normalize(draft.category, type: draft.type),
            reason: reason,
            sourceType: "screenshot_queue",
            attributionVerified: true,
            blocksRuleLearning: true,
            queueJobId: jobId,
            ocrText: ocrText,
            lastOutcome: lastOutcome,
            isOCRFallback: isOCRFallback,
            isImageUnsupported: isImageUnsupported
        )
        if let idx = candidate.firstIndex(where: { $0.id == id }) {
            candidate[idx] = item
        } else {
            candidate.insert(item, at: 0)
        }
        return commit(candidate) ? id : ""
    }

    @discardableResult
    func removeScreenshotFailure(jobId: UUID) -> Bool {
        guard ensureLoaded() else { return false }
        var candidate = items
        let id = "scr:\(jobId.uuidString.lowercased())"
        candidate.removeAll { $0.id == id }
        return commit(candidate)
    }

    @discardableResult
    func removeScreenshotItems(jobId: UUID) -> Bool {
        guard ensureLoaded() else { return false }
        var candidate = items
        let failId = "scr:\(jobId.uuidString.lowercased())"
        let okId = "scrok:\(jobId.uuidString.lowercased())"
        candidate.removeAll { $0.id == failId || $0.id == okId || $0.queueJobId == jobId }
        return commit(candidate)
    }

    /// Scans historical "其他" transactions and produces read-only candidates WITHOUT modifying any Tx.
    @discardableResult
    func scanHistoricalOtherCandidates(txs: [Tx]) -> Int {
        guard ensureLoaded() else { return 0 }
        var added = 0
        let userRules = CategoryRuleStore.shared.activeRules
        for tx in txs where tx.category == "其他" {
            let id = "hist:\(tx.id.uuidString.lowercased())"
            if items.contains(where: { $0.id == id || $0.id == "cls:\(tx.id.uuidString.lowercased())" }) {
                continue
            }
            let res = CategoryResolver.resolve(
                merchant: tx.merchant,
                product: tx.note,
                note: "",
                platform: tx.platform,
                type: tx.type,
                date: tx.date,
                userRules: userRules
            )
            // Only emit candidate when there's a useful suggestion or explicit misaligned/repayment guard
            guard res.category != "其他" || res.source == .repaymentWarning || res.source == .misalignedSampleGuard else {
                continue
            }
            let reason: String
            switch res.source {
            case .misalignedSampleGuard: reason = "历史错位样本（禁学规则），建议确认"
            case .repaymentWarning: reason = "历史疑似还款，请核对是否重复计支出"
            case .supermarketPolicy: reason = "历史「其他」候选（超市一律记购物）"
            default: reason = "历史「其他」候选，确认后才更新"
            }
            let saved = enqueue(PendingReviewItem(
                id: id,
                kind: .historicalOther,
                txId: tx.id,
                dayKey: DiaryCalendar.calendarDayKey(for: tx.date),
                eventTime: tx.date,
                txType: tx.type,
                amountCents: tx.amountCents,
                merchant: tx.merchant,
                note: tx.note,
                suggestedCategory: res.category,
                reason: reason,
                attributionVerified: true,
                blocksRuleLearning: res.blocksRuleLearning
            ))
            if saved { added += 1 }
        }
        return added
    }

    @discardableResult
    func remove(id: String) -> Bool {
        guard ensureLoaded() else { return false }
        var candidate = items
        candidate.removeAll { $0.id == id }
        return commit(candidate)
    }

    func mergeServerCandidates(_ serverItems: [XiaoerCandidatePayload]) {
        guard Self.xiaoerBillCandidatesEnabled else {
            purgeXiaoerBillCandidates()
            return
        }
        guard ensureLoaded() else { return }
        var candidate = items
        let serverIds = Set(serverItems.map(\.id))
        // Remove stale server candidates that are no longer pending on server
        candidate.removeAll { item in
            guard let sid = item.serverCandidateId else { return false }
            return !serverIds.contains(sid)
        }
        for s in serverItems {
            let id = "srv:\(s.id)"
            guard !candidate.contains(where: { $0.id == id }) else { continue }
            let kind: PendingReviewKind = (s.kind == "missed_expense") ? .xiaoerMissedExpense : .xiaoerContextNote
            let eventDate = s.eventTime > 0
                ? Date(timeIntervalSince1970: Double(s.eventTime) / 1000.0)
                : (DiaryCalendar.date(fromDayKey: s.dayKey) ?? Date())
            candidate.append(PendingReviewItem(
                id: id,
                kind: kind,
                txId: s.txId.flatMap { UUID(uuidString: $0) },
                dayKey: s.dayKey,
                eventTime: eventDate,
                txType: .expense,
                amountCents: s.suggestedAmountCents ?? 0,
                merchant: s.suggestedMerchant ?? "",
                note: "",
                suggestedCategory: CategorySystem.normalize(s.suggestedCategory ?? "其他", type: .expense),
                suggestedNote: s.suggestedNote ?? "",
                reason: s.sourceType == "footprint" ? "足迹时间匹配，可补充备注" : "小耳转写提及消费，请确认归属与内容",
                sourceType: s.sourceType,
                attributionVerified: s.attributionVerified,
                attributionWarning: s.attributionWarning ?? "",
                evidenceSnippet: s.evidenceSnippet ?? "",
                blocksRuleLearning: true,
                serverCandidateId: s.id
            ))
        }
        _ = commit(candidate)
    }
}
