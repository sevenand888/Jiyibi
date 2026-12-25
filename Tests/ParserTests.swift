// Migrated from Tests/parser_main.swift to Swift Testing (P0-1, 2026-12-22).
// Assertions preserved verbatim; failure counter asserted at the end.
import Foundation
import Testing
@testable import Bookkeeping

struct ParserTests {
    @Test func billParserSamples() {
        // Synthetic OCR receipts covering platform, amount, merchant and payment method.
        let samples: [(name: String, text: String, cents: Int, merchant: String, platform: String, method: String)] = [
            ("支付宝账单详情", """
            10:20
            账单详情
            示例科技服务
            -1.00
            交易成功
            支付时间 2026-01-02 10:20:30
            付款方式 花呗
            商品说明 示例API服务(199******00)
            查看购物详情
            支付奖励 立即领取2积分
            收单机构 招商银行股份有限公司
            清算机构 网联清算有限公司
            收款方全称 示例科技服务有限公司
            更多
            账单管理
            账单分类 商业服务
            标签 请选择
            """, 100, "示例科技服务", "支付宝", "花呗"),
            ("支付宝支付成功", """
            10:20
            支付成功
            完成
            ¥1.00
            示例科技服务 ¥1.00
            交易方式 花呗
            体验金+18 支付宝积分+2 一键领
            支付有礼
            大学生领3笔到店支付立减
            逛网商贷领 200元 贷款免息额度
            网商贷
            回首页 返回商家
            """, 100, "示例科技服务", "支付宝", "花呗"),
            ("微信账单详情", """
            10:20
            全部账单
            示例科技服务
            -1.00
            当前状态 支付成功
            支付时间 2026年01月02日 10:20:00
            商品 示例API服务(199******00)
            商户全称 示例科技服务有限公司
            收单机构 招商银行股份有限公司
            支付方式 零钱
            交易单号 9900000000202601010000000001
            商户单号 990000000000000000000001
            账单服务
            本服务由财付通提供
            """, 100, "示例科技服务", "微信", "零钱"),
            ("微信支付成功", """
            10:20
            支付成功
            示例科技服务
            ¥1.00
            摇一摇，有优惠
            完成
            """, 100, "示例科技服务", "微信", ""),
            ("微信支付成功+通知横幅", """
            10:20
            微信支付
            已支付 ¥1.00
            示例科技服务
            ¥1.00
            摇一摇，有优惠
            完成
            """, 100, "示例科技服务", "微信", ""),
            ("餐饮大额支付宝详情", """
            账单详情
            海底捞火锅示例店
            -286.50
            交易成功
            支付时间 2026-01-01 18:00:00
            付款方式 招商银行信用卡(0001)
            商品说明 餐饮消费
            支付奖励 立即领取286积分
            """, 28650, "海底捞火锅示例店", "支付宝", "招商银行信用卡(0001)"),
            ("支付宝详情两列分开读", """
            账单详情
            示例科技服务
            -1.00
            交易成功
            支付时间
            付款方式
            商品说明
            支付奖励
            收单机构
            2026-01-02 10:20:30
            花呗
            示例API服务(199******00)
            立即领取2积分
            招商银行股份有限公司
            """, 100, "示例科技服务", "支付宝", ""),

            ("抖音团购支付宝成功", """
            支付成功
            ¥9.90
            抖音生活服务商家 ¥ 9.90
            付款方式 招商银行储蓄卡(0000)
            +2 支付宝积分 立即领
            +5g 绿色能量 立即领
            """, 990, "", "支付宝", "招商银行储蓄卡(0000)"),
        ]

        var failures = 0
        for s in samples {
            let p = BillParser.parse(s.text)
            let ok = p.amountCents == s.cents && p.merchant == s.merchant && p.platform == s.platform && p.paymentMethod == s.method
            print("\(ok ? "PASS" : "FAIL") \(s.name): amount=\(p.amountCents.map { yuan(Double($0)/100) } ?? "nil") merchant=\(p.merchant) platform=\(p.platform) method=\(p.paymentMethod) category=\(p.category) product=\(p.product) date=\(p.date)")
            if !ok { failures += 1 }
        }
        #expect(failures == 0)
    }
}
