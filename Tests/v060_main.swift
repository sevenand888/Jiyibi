import Foundation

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

print(v060Failures == 0 ? "ALL V060 TESTS PASS" : "\(v060Failures) FAILURES")
exit(v060Failures == 0 ? 0 : 1)
