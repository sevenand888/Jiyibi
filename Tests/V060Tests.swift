// Migrated from Tests/v060_main.swift to Swift Testing (P0-1, 2026-12-22).
// Assertions preserved verbatim; failure counter asserted at the end.
import Foundation
import Testing
@testable import Bookkeeping

struct CategoryHierarchyAndLearningTests {
    @Test func mealsAndDailyAreNestedWithoutChangingKeys() {
        let available = ["餐饮·早餐", "餐饮·午餐", "餐饮·晚餐", "餐饮", "日常·理发", "日常·电费", "日用", "居住", "通讯", "购物·数码", "购物"]
        let groups = CategoryHierarchy.families(available: available, type: .expense, appearances: [])
        #expect(groups.map(\.name) == ["餐饮", "日常", "购物"])
        #expect(groups[0].categories == ["餐饮", "餐饮·早餐", "餐饮·午餐", "餐饮·晚餐"])
        #expect(groups[1].categories.contains("日常·理发"))
        #expect(groups[1].categories.contains("居住"))
        #expect(Set(groups.flatMap(\.categories)) == Set(available))
        let byFrequency = CategoryHierarchy.families(available: ["餐饮·晚餐", "餐饮·午餐", "餐饮", "餐饮·早餐"], type: .expense, appearances: [])
        #expect(byFrequency.first?.categories == ["餐饮", "餐饮·早餐", "餐饮·午餐", "餐饮·晚餐"])
    }

    @Test func categoryAppearanceRoundTripsAndReparentsWithoutRenaming() throws {
        let suite = "bookkeeping-category-style-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CategoryAppearanceStore(defaults: defaults)
        #expect(store.set(category: "咖啡", type: .expense, parent: "餐饮", symbol: "cup.and.saucer.fill"))
        let reloaded = CategoryAppearanceStore(defaults: defaults)
        #expect(reloaded.entry(for: "咖啡", type: .expense)?.symbol == "cup.and.saucer.fill")
        #expect(CategoryHierarchy.families(available: ["咖啡"], type: .expense, appearances: reloaded.entries).first?.name == "餐饮")
        #expect(!store.set(category: "咖啡", type: .expense, parent: "咖啡", symbol: "tag.fill"))
        #expect(!store.set(category: "咖啡", type: .expense, parent: "餐饮", symbol: "not.a.real.symbol"))
        #expect(reloaded.set(category: "咖啡", type: .expense, parent: "日常", symbol: "cup.and.saucer.fill"))
        #expect(reloaded.entries.first?.category == "咖啡")
    }

    @Test func customSecondaryNamesAndMealRulesStayDistinct() {
        #expect(CategoryHierarchy.categoryName(leaf: " 咖啡 ", parent: "餐饮") == "餐饮·咖啡")
        #expect(CategoryHierarchy.categoryName(leaf: "早餐", parent: "餐饮·饮食") == nil)
        #expect(CategoryHierarchy.categoryName(leaf: "餐饮", parent: "餐饮") == nil)
        #expect(CategorySystem.normalize("奖金·竞赛", type: .income) == "奖金·竞赛")
        #expect(CategorySystem.normalize("餐饮·咖啡", type: .expense) == "餐饮·咖啡")
        #expect(!CategoryResolver.isDiningCategory("餐饮·咖啡"))
        #expect(CategoryResolver.isDiningCategory("餐饮·早餐"))
    }

    private var samples: [CategoryLearningSample] {
        [CategoryLearningSample(clue: "青禾书店", type: .expense, category: "学习"),
         CategoryLearningSample(clue: "青禾书店", type: .expense, category: "学习")]
    }

    private var proposal: LearnedCategoryProposal {
        LearnedCategoryProposal(pattern: "青禾书店", category: "学习", matchType: .exact, confidence: 0.99, reason: "两笔用户确认的书店消费一致")
    }

    @Test func learningRequiresIndependentConsistentEvidence() {
        let evidence = samples
        #expect(CategoryRuleLearner.validate(proposal, supporting: evidence, all: evidence, available: ["学习", "购物"]))
        #expect(!CategoryRuleLearner.validate(proposal, supporting: [evidence[0], evidence[0]], all: evidence, available: ["学习"]))
        let conflict = evidence + [CategoryLearningSample(clue: "青禾书店", type: .expense, category: "购物")]
        #expect(!CategoryRuleLearner.validate(proposal, supporting: evidence, all: conflict, available: ["学习", "购物"]))
        #expect(!CategoryRuleLearner.validate(proposal, supporting: evidence, all: evidence, available: ["购物"]))
        let broad = LearnedCategoryProposal(pattern: "微信", category: "学习", matchType: .contains, confidence: 0.99, reason: "不可信建议")
        #expect(!CategoryRuleLearner.validate(broad, supporting: evidence, all: evidence, available: ["学习"]))
        let low = LearnedCategoryProposal(pattern: "青禾书店", category: "学习", matchType: .exact, confidence: 0.8, reason: "证据不足")
        #expect(!CategoryRuleLearner.validate(low, supporting: evidence, all: evidence, available: ["学习"]))
    }

    @Test func historicalLearningSkipsUnconfirmedAndImportedRecords() {
        let accepted = Tx(type: .expense, amountCents: 1000, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(), source: "chat")
        var pending = accepted; pending.id = UUID()
        var imported = accepted; imported.id = UUID(); imported.source = "server"
        var blocked = accepted; blocked.id = UUID(); blocked.merchant = "支付宝"
        let history = CategoryLearningSample.confirmedHistory([accepted, pending, imported, blocked], excluding: [pending.id])
        #expect(history.map(\.id) == [accepted.id])
    }

    @Test func aiRulePersistsMatchesAndHonorsDeletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("rules.json")
        let store = CategoryRuleStore(fileURL: file)
        #expect(store.acceptLearned(proposal, type: .expense, evidenceCount: 2))
        let reloaded = CategoryRuleStore(fileURL: file)
        let rule = try #require(reloaded.activeRules.first)
        #expect(rule.origin == "ai")
        let result = CategoryResolver.resolve(merchant: "青禾书店", product: "书", note: "", type: .expense, date: Date(), userRules: reloaded.activeRules)
        #expect(result.category == "学习")
        #expect(result.source == .userRule)
        reloaded.delete(id: rule.id)
        #expect(reloaded.activeRules.isEmpty)
        #expect(reloaded.supersededRules.isEmpty)
        #expect(!reloaded.acceptLearned(proposal, type: .expense, evidenceCount: 3))
        let afterRestart = CategoryRuleStore(fileURL: file)
        #expect(!afterRestart.acceptLearned(proposal, type: .expense, evidenceCount: 3))
    }

    @Test func userRuleWinsAndOldRuleFilesDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("rules.json")
        let legacy = CategoryRule(pattern: "青禾书店", category: "购物")
        try JSONEncoder().encode([legacy]).write(to: file)
        let store = CategoryRuleStore(fileURL: file)
        #expect(store.activeRules.count == 1)
        #expect(!store.acceptLearned(proposal, type: .expense, evidenceCount: 2))
        #expect(store.activeRules.first?.category == "购物")
        let olderUser = CategoryRule(pattern: "青禾", category: "购物", updatedAt: Date(timeIntervalSince1970: 1))
        let newerAI = CategoryRule(pattern: "青禾书店", matchType: .exact, category: "学习", origin: "ai")
        let resolved = CategoryResolver.resolve(merchant: "青禾书店", product: "书", note: "", type: .expense, date: Date(), userRules: [newerAI, olderUser])
        #expect(resolved.category == "购物")
        #expect(resolved.matchedRuleId == olderUser.id)
    }

    @Test func learningUsesExistingTransportWithTypedOutput() async throws {
        let evidence = samples
        let proposed = proposal
        let output = String(decoding: try JSONEncoder().encode(proposed), as: UTF8.self)
        let response = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": output]]]])
        let handler: AITransport.Handler = { request in
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["model"] as? String == "fixture-model")
            #expect((json["response_format"] as? [String: String])?["type"] == "json_object")
            return (response, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let result = try await CategoryRuleLearner.propose(samples: evidence, available: ["学习"], url: URL(string: "https://fixture.invalid/chat/completions")!, apiKey: "fixture", model: "fixture-model", handler: handler)
        #expect(result == proposed)
        #expect(CategoryRuleLearner.validate(result, supporting: evidence, all: evidence, available: ["学习"]))
    }
    @Test func automaticEvidenceRequiresThreeIndependentSamplesAndFullClue() {
        let automatic = (0..<3).map { _ in CategoryLearningSample(clue: "青禾书店", type: .expense, category: "学习", evidence: "automatic") }
        #expect(!CategoryRuleLearner.validate(proposal, supporting: Array(automatic.prefix(2)), all: automatic, available: ["学习"]))
        #expect(CategoryRuleLearner.validate(proposal, supporting: automatic, all: automatic, available: ["学习"]))
        #expect(!CategoryRuleLearner.hasEnoughEvidence([automatic[0], automatic[0], automatic[1]]))
        let shortened = LearnedCategoryProposal(pattern: "青禾", category: "学习", matchType: .contains, confidence: 0.99, reason: "不可扩大商户")
        #expect(!CategoryRuleLearner.validate(shortened, supporting: automatic, all: automatic, available: ["学习"]))
        let normalized = CategoryLearningSample(clue: "ＡＢＣ　便利店", type: .expense, category: "购物")
        let other = CategoryLearningSample(clue: "abc  便利店", type: .expense, category: "购物")
        #expect(normalized.key == other.key)
    }

    @MainActor @Test func explicitCorrectionLearnsOfflineEvenWhenPending() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-correction-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "categoryAILearningEnabled")
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        let tx = Tx(type: .expense, amountCents: 1200, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(), source: "screenshot")
        let coordinator = CategoryLearningCoordinator(fileURL: directory.appendingPathComponent("samples.json"), defaults: defaults,
            ruleStore: rules, transactions: { [tx] }, pendingIDs: { [tx.id] }, categories: { _ in ["学习"] }, automaticScheduling: false)
        coordinator.observe(tx, categoryChanged: true)
        #expect(coordinator.sampleCount == 1)
        #expect(coordinator.status.contains("已记住"))
        #expect(rules.activeRules.first?.matchType == .exact)
        let reloaded = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        let exact = CategoryResolver.resolve(merchant: tx.merchant, product: "", note: "", type: tx.type, date: tx.date, userRules: reloaded.activeRules)
        #expect(exact.category == "学习")
        let otherMerchant = CategoryResolver.resolve(merchant: "青禾书店另一家", product: "", note: "", type: tx.type, date: tx.date, userRules: reloaded.activeRules)
        #expect(otherMerchant.matchedRuleId == nil)
        #expect(rules.confirmRule(merchant: "付款", type: .expense, category: "学习") == nil)
    }

    @MainActor @Test func screenshotsAccumulateWithoutSelfTrainingAfterRuleMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-automatic-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        var ledger = (0..<2).map { index in Tx(type: .expense, amountCents: 1000 + index, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(timeIntervalSince1970: Double(1_766_000_000 + index * 600)), source: "screenshot") }
        var requests = 0
        let expected = proposal
        let coordinator = CategoryLearningCoordinator(fileURL: directory.appendingPathComponent("samples.json"), defaults: defaults,
            ruleStore: rules, transactions: { ledger }, pendingIDs: { [] }, categories: { _ in ["学习"] },
            proposalOperation: { _, _ in requests += 1; return expected }, automaticScheduling: false)
        coordinator.observe(ledger[0]); coordinator.observe(ledger[0]); coordinator.observe(ledger[1])
        #expect(coordinator.sampleCount == 2)
        await coordinator.learn()
        #expect(requests == 0)
        var third = ledger[1]; third.id = UUID(); third.date = third.date.addingTimeInterval(600); ledger.append(third)
        coordinator.observe(third)
        await coordinator.learn()
        #expect(requests == 1)
        #expect(rules.activeRules.first?.origin == "ai")
        var fourth = ledger[0]; fourth.id = UUID(); ledger.append(fourth)
        coordinator.observe(fourth)
        await coordinator.learn(retry: true)
        #expect(requests == 1)
        #expect(coordinator.sampleCount == 3)
        #expect(coordinator.pendingGroupCount == 0)
    }

    @MainActor @Test func learningFailureRetriesAndCheckedEvidenceSurvivesRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-retry-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        let ledger = (0..<3).map { _ in Tx(type: .expense, amountCents: 1200, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(), source: "screenshot") }
        let file = directory.appendingPathComponent("samples.json")
        var requests = 0
        let invalid = LearnedCategoryProposal(pattern: "青禾书店", category: "学习", matchType: .exact, confidence: 0.1, reason: "置信不足")
        let operation: CategoryLearningCoordinator.ProposalOperation = { _, _ in
            requests += 1
            if requests == 1 { throw URLError(.timedOut) }
            return invalid
        }
        let coordinator = CategoryLearningCoordinator(fileURL: file, defaults: defaults, ruleStore: rules,
            transactions: { ledger }, pendingIDs: { [] }, categories: { _ in ["学习"] }, proposalOperation: operation, automaticScheduling: false)
        ledger.forEach { coordinator.observe($0) }
        await coordinator.learn()
        #expect(requests == 1)
        await coordinator.learn()
        #expect(requests == 1)
        await coordinator.learn(retry: true)
        #expect(requests == 2)
        let reopened = CategoryLearningCoordinator(fileURL: file, defaults: defaults, ruleStore: rules,
            transactions: { ledger }, pendingIDs: { [] }, categories: { _ in ["学习"] }, proposalOperation: operation, automaticScheduling: false)
        await reopened.learn()
        #expect(requests == 2)
        #expect(reopened.waitingReasons.contains { $0.contains("未通过本地校验") })
        await reopened.learn(retry: true)
        #expect(requests == 3)
    }

    @MainActor @Test func ruleWriteFailureDoesNotPublishOrClaimInstallation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-write-failure-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"), writer: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        let tx = Tx(type: .expense, amountCents: 1200, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(), source: "manual")
        let coordinator = CategoryLearningCoordinator(fileURL: directory.appendingPathComponent("samples.json"), defaults: defaults,
            ruleStore: rules, transactions: { [tx] }, pendingIDs: { [] }, automaticScheduling: false)
        coordinator.observe(tx, categoryChanged: true)
        #expect(rules.activeRules.isEmpty)
        #expect(!coordinator.status.contains("已记住"))
        #expect(rules.persistenceError != nil)
        let accepted = rules.acceptLearned(proposal, type: .expense, evidenceCount: 3)
        #expect(!accepted)
        #expect(rules.activeRules.isEmpty)
        // Legacy samples with no evidence field retain their confirmed meaning.
        let legacy = samples[0]
        let decoded = try JSONDecoder().decode(CategoryLearningSample.self, from: JSONEncoder().encode(legacy))
        #expect(decoded.evidence == nil)
        #expect(!decoded.isAutomatic)
    }

    @MainActor @Test func evidenceArrivingDuringLearningCoalescesAnotherRun() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-coalescing-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        var ledger = (0..<3).map { _ in Tx(type: .expense, amountCents: 1200, category: "学习", note: "书", merchant: "青禾书店", platform: "", date: Date(), source: "screenshot") }
        var requests = 0
        var coordinator: CategoryLearningCoordinator!
        let expected = proposal
        coordinator = CategoryLearningCoordinator(fileURL: directory.appendingPathComponent("samples.json"), defaults: defaults,
            ruleStore: rules, transactions: { ledger }, pendingIDs: { [] }, categories: { _ in ["学习"] },
            proposalOperation: { _, _ in
                await MainActor.run {
                    requests += 1
                    if requests == 1 {
                        var next = ledger[0]; next.id = UUID(); ledger.append(next)
                        coordinator.observe(next)
                    }
                }
                return expected
            })
        ledger.forEach { coordinator.observe($0) }
        await coordinator.learn()
        for _ in 0..<30 {
            if requests >= 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(requests == 2)
        #expect(rules.activeRules.count == 1)
        coordinator.enabled = false
    }

    @MainActor @Test func contentRuleHitsAreCoverageWithoutNewEvidenceOrHitSideEffects() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "category-content-hit-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let rules = CategoryRuleStore(fileURL: directory.appendingPathComponent("rules.json"))
        let remembered = rules.confirmRule(merchant: "图书", type: .expense, category: "学习")
        #expect(remembered != nil)
        let tx = Tx(type: .expense, amountCents: 1200, category: "学习", note: "图书资料", merchant: "示例综合服务", platform: "", date: Date(), source: "screenshot")
        var requests = 0
        let expected = proposal
        let coordinator = CategoryLearningCoordinator(fileURL: directory.appendingPathComponent("samples.json"), defaults: defaults,
            ruleStore: rules, transactions: { [tx] }, pendingIDs: { [] }, categories: { _ in ["学习"] },
            proposalOperation: { _, _ in requests += 1; return expected }, automaticScheduling: false)
        coordinator.observe(tx)
        #expect(coordinator.sampleCount == 0)
        await coordinator.learn()
        #expect(coordinator.sampleCount == 0)
        #expect(requests == 0)
        #expect(rules.activeRules.first?.hitCount == 0)
    }

}

struct V060Tests {
    @Test func v060Features() {
        // Synthetic self-test suite for v0.6.0 (build 15) features.
        // Contains ONLY fictional data (zero personal information).
        // Compile on macOS (iOS Simulator SDK / XCTest or SwiftUI module context) alongside App sources.

        var v060Failures = 0

        func expectV060(_ cond: @autoclosure () -> Bool, _ name: String) {
            if cond() {
                print("PASS \(name)")
            } else {
                print("FAIL \(name)")
                v060Failures += 1
            }
        }

        func makeSHDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }

        // 1) Secondary categories preserved (never flattened into 餐饮/交通/购物/日常/医疗)
        expectV060(CategorySystem.normalize("餐饮·午餐", type: .expense) == "餐饮·午餐", "餐饮·午餐 preserved")
        expectV060(CategorySystem.normalize("午餐", type: .expense) == "餐饮·午餐", "午餐 -> 餐饮·午餐")
        expectV060(CategorySystem.normalize("早餐", type: .expense) == "餐饮·早餐", "早餐 -> 餐饮·早餐")
        expectV060(CategorySystem.normalize("晚餐", type: .expense) == "餐饮·晚餐", "晚餐 -> 餐饮·晚餐")
        expectV060(CategorySystem.normalize("零食", type: .expense) == "零食", "零食 preserved")
        expectV060(CategorySystem.normalize("水果", type: .expense) == "水果", "水果 preserved")
        expectV060(CategorySystem.normalize("烟酒", type: .expense) == "烟酒", "烟酒 preserved")
        expectV060(CategorySystem.normalize("地铁", type: .expense) == "交通·地铁", "地铁 -> 交通·地铁")
        expectV060(CategorySystem.normalize("电动车充电", type: .expense) == "交通·充电", "电动车充电 -> 交通·充电")
        expectV060(CategorySystem.normalize("手机壳", type: .expense) == "购物·数码", "手机壳 -> 购物·数码")
        expectV060(CategorySystem.normalize("北面", type: .expense) == "购物·服饰", "北面 -> 购物·服饰")
        expectV060(CategorySystem.normalize("剪头", type: .expense) == "日常·理发", "剪头 -> 日常·理发")
        expectV060(CategorySystem.normalize("电费", type: .expense) == "日常·电费", "电费 -> 日常·电费")
        expectV060(CategorySystem.normalize("AI", type: .expense) == "AI", "AI preserved")
        expectV060(CategorySystem.normalize("疫苗", type: .expense) == "宠物", "疫苗 -> 宠物 (not 医疗)")

        // 2) Supermarket 15:10 policy: always 购物, never pending
        let aldi = CategoryResolver.resolve(merchant: "奥乐齐", product: "肉卷", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 18, 30), userRules: [])
        expectV060(aldi.category == "购物" && !aldi.needsPendingReview && aldi.source == .supermarketPolicy, "奥乐齐 -> 购物, no pending")
        let hema = CategoryResolver.resolve(merchant: "盒马鲜生", product: "水果", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 19, 0), userRules: [])
        expectV060(hema.category == "购物" && !hema.needsPendingReview, "盒马 -> 购物, no pending")

        // 3) Dining merchants split by payment hour (11-14午餐, 17-21晚餐, <10早餐, else pending)
        let pglLunch = CategoryResolver.resolve(merchant: "胖哥俩", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 12, 30), userRules: [])
        expectV060(pglLunch.category == "餐饮·午餐" && !pglLunch.needsPendingReview, "胖哥俩 12:30 -> 餐饮·午餐")
        let zjfDinner = CategoryResolver.resolve(merchant: "猪脚饭", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 19, 10), userRules: [])
        expectV060(zjfDinner.category == "餐饮·晚餐" && !zjfDinner.needsPendingReview, "猪脚饭 19:10 -> 餐饮·晚餐")
        let zjfBreakfast = CategoryResolver.resolve(merchant: "猪脚饭", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 8, 20), userRules: [])
        expectV060(zjfBreakfast.category == "餐饮·早餐" && !zjfBreakfast.needsPendingReview, "猪脚饭 08:20 -> 餐饮·早餐")
        let zjfOff = CategoryResolver.resolve(merchant: "猪脚饭", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 15, 30), userRules: [])
        expectV060(zjfOff.needsPendingReview, "猪脚饭 15:30 -> pending review")

        // 4) Platform names excluded from rule learning; inspect order content
        expectV060(CategoryResolver.isBlockedFromRuleLearning(merchant: "美团"), "美团 blocked from rule learning")
        expectV060(CategoryResolver.isBlockedFromRuleLearning(merchant: "支付宝"), "支付宝 blocked from rule learning")
        let platHit = CategoryResolver.resolve(merchant: "美团", product: "好想来零食", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 16, 0), userRules: [])
        expectV060(platHit.category == "零食" && platHit.blocksRuleLearning, "Platform inspects order content and blocks merchant rule")

        // 5) Misaligned samples blocked from rule learning
        expectV060(CategoryResolver.isBlockedFromRuleLearning(merchant: "支付宝学生认证"), "支付宝学生认证 blocked")
        expectV060(CategoryResolver.isBlockedFromRuleLearning(merchant: "iphone签名证书"), "iphone签名证书 blocked")
        expectV060(CategoryResolver.isBlockedFromRuleLearning(merchant: "示例错位商户"), "示例错位商户 blocked")

        // 6) Cross-category ambiguous & dessert -> pending queue
        let yunlong = CategoryResolver.resolve(merchant: "云龙", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 20, 0), userRules: [])
        expectV060(yunlong.needsPendingReview && yunlong.source == .ambiguousCrossCategory, "云龙 enters pending queue")
        let dq = CategoryResolver.resolve(merchant: "DQ冰激淋", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 15, 0), userRules: [])
        expectV060(dq.category == "零食" && dq.needsPendingReview, "DQ冰激淋 defaults to 零食 + pending")

        // 7) User rule priority overrides AI & skips AI call
        let userRule = CategoryRule(pattern: "巷口小店", matchType: .contains, type: .expense, category: "零食", isActive: true)
        let hit = CategoryResolver.resolve(merchant: "巷口小店", product: "", note: "", type: .expense, date: makeSHDate(2026, 12, 21, 12, 0), userRules: [userRule])
        expectV060(hit.source == .userRule && hit.category == "零食" && !hit.needsPendingReview, "User rule takes priority")

        // 8) Local diary understanding (saver mode): NO bill candidate when no explicit amount
        let noAmt = DiaryLocalUnderstanding.build(rawText: "今天下班去散步吹风，心情不错", existingDraft: nil)
        expectV060(noAmt.billCandidates.isEmpty, "No amount -> empty bill candidates")
        let approxAmt = DiaryLocalUnderstanding.build(rawText: "今天大概花了 50 元吧", existingDraft: nil)
        expectV060(approxAmt.billCandidates.isEmpty, "Approximate amount rejected cleanly")
        let explicitAmt = DiaryLocalUnderstanding.build(rawText: "中午猪脚饭花了 22.5 元", existingDraft: nil)
        expectV060(explicitAmt.billCandidates.count == 1 && explicitAmt.billCandidates[0].amount == 22.5, "Explicit amount emits bill candidate")
        #expect(v060Failures == 0)
    }
}
