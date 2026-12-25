import Foundation

/// 流水字段统一语义（build 24）：
/// - `merchant` = 商户/平台名（小字，如拼多多、牛呀鸭衢州鸭头、金饭碗）
/// - `note` = 商品总结（大字，如猫粮、鸭锁骨、鸭脖、盒饭）
/// 存量数据来源不一（手动表单曾只有一个「备注」框、编辑表单商户在前），
/// 一次性迁移用保守启发式把明显反了的行对调，拿不准的不动。
enum TxSemantics {
    enum Kind { case merchantLike, productLike, junk, unknown }

    /// 已知平台/渠道/商户品牌词（命中即商户侧）
    static let merchantWords: [String] = [
        "拼多多", "京东", "淘宝", "天猫", "盒马", "奥乐齐", "美团", "饿了么", "抖音", "快手",
        "支付宝", "微信", "云闪付", "花呗", "零钱",
        "胖哥俩", "塔斯汀", "金饭碗", "阿椒妈", "嘎嘎香", "牛呀鸭", "深度求索", "DeepSeek",
        "OpenAI", "Anthropic", "阿里云", "百炼", "星巴克", "瑞幸", "麦当劳", "肯德基",
        "全家", "罗森", "便利蜂", "山姆", "Costco", "宜家", "小米", "华为", "苹果",
        "中国移动", "中国联通", "中国电信", "国家电网", "上海燃气", "滴滴", "高德",
    ]

    /// 已知商品/品类词（命中即商品侧）
    static let productWords: [String] = [
        "猫粮", "猫砂", "狗粮", "宠物", "盒饭", "猪脚饭", "卤肉饭", "鸭锁骨", "鸭脖", "鸭头",
        "汉堡", "拌面", "拉面", "米饭", "炒饭", "盖饭", "套餐", "咖啡", "奶茶", "牛奶", "鸡蛋",
        "榴莲", "水果", "零食", "理发", "电费", "水费", "燃气费", "话费", "宽带", "地铁", "公交",
        "充电", "打车", "工资", "退款", "订阅", "充值", "转接头", "数据线", "充电器", "耳机",
        "超市购物", "日用品", "药品", "挂号", "电影票", "机票", "火车票", "酒店",
    ]

    /// 渠道/支付/地址垃圾：不是商品，也不是商户简称
    static func isJunk(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return true }
        let junkPhrases = [
            "订单", "银行卡", "信用卡", "储蓄卡", "支付成功", "付款方式", "交易方式",
            "订单号", "交易号", "流水号", "待使用", "已支付", "消费", "团购",
            "距你", "公里", "km", "查看详情", "联系商家", "再来一单", "赠送好友", "去使用",
        ]
        // 纯渠道组合如「京东订单 · 银行卡」
        let parts = s.components(separatedBy: CharacterSet(charactersIn: "·、，,|/ ")).filter { !$0.isEmpty }
        if parts.count > 1, parts.allSatisfy({ part in
            junkPhrases.contains(where: { part.contains($0) })
                || merchantWords.contains(where: { part == $0 })
        }) { return true }
        if junkPhrases.contains(where: { s == $0 }) { return true }
        // 含渠道/订单词且无商品词（如「京东订单」）也是垃圾
        if junkPhrases.contains(where: { s.contains($0) }),
           !productWords.contains(where: { s.contains($0) }) { return true }
        // 门店地址/分店名：含广场/路/街/号/店且较长，如「示例路商业广场店」
        let addressMarks = ["广场", "购物中心", "商场", "路", "街", "号楼", "小区", "大厦"]
        if s.count >= 7, addressMarks.contains(where: { s.contains($0) }) { return true }
        return false
    }

    /// 商户名清洗：去掉分店/地址后缀，保留品牌简称
    /// 「海底捞火锅示例路门店」→「海底捞火锅」，「金饭碗（示例店）」→「金饭碗」
    static func cleanMerchant(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "（") { s = String(s[..<r.lowerBound]) }
        if let r = s.range(of: "(") { s = String(s[..<r.lowerBound]) }
        for city in ["上海", "北京", "广州", "深圳", "杭州", "成都", "南京", "武汉", "西安", "重庆"] {
            if let r = s.range(of: city), r.lowerBound != s.startIndex, s.hasSuffix("店") {
                s = String(s[..<r.lowerBound])
                break
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func classify(_ raw: String) -> Kind {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return .unknown }
        if isJunk(s) { return .junk }
        let merchantHit = merchantWords.contains(where: { s.contains($0) })
        let productHit = productWords.contains(where: { s.contains($0) })
        if merchantHit && !productHit { return .merchantLike }
        if productHit && !merchantHit { return .productLike }
        if merchantHit && productHit {
            // 商户词在开头（如「牛呀鸭衢州鸭头」含鸭头）仍是商户名
            if merchantWords.contains(where: { s.hasPrefix($0) }) { return .merchantLike }
            return s.count <= 5 ? .merchantLike : .productLike
        }
        return .unknown
    }

    /// 是否应把 merchant/note 对调（保守：只动证据明确的行）
    static func shouldSwap(merchant: String, note: String) -> Bool {
        let m = classify(merchant)
        let n = classify(note)
        // merchant 是商品、note 是商户/平台 → 反了（如 merchant=猫粮, note=拼多多）
        if m == .productLike && n == .merchantLike { return true }
        return false
    }

    /// merchant 是已知商品词且 note 为空 → 商品归位到 note（大字），商户留空
    static func shouldMoveMerchantToNote(merchant: String, note: String) -> Bool {
        note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && classify(merchant) == .productLike
    }

    /// 去掉 note 尾部拼上的付款方式（如「鸭锁骨 · 银行卡」→「鸭锁骨」）
    static func stripPaymentSuffix(_ note: String) -> String {
        var parts = note.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        let payments = ["银行卡", "信用卡", "花呗", "零钱", "微信", "支付宝", "云闪付", "余额宝"]
        while parts.count > 1, let last = parts.last, payments.contains(last) {
            parts.removeLast()
        }
        return parts.joined(separator: " · ")
    }

    /// 商品清洗：识别不到（空/地址/渠道垃圾）时用商户名临时代替大字并标记待人工确认；
    /// 商户也没有时才用分类末级名。绝不用地址/渠道垃圾当商品。
    static func resolveProduct(_ product: String, merchant: String, category: String) -> (product: String, needsReview: Bool) {
        let p = stripPaymentSuffix(product.trimmingCharacters(in: .whitespacesAndNewlines))
        if !p.isEmpty, !isJunk(p) { return (p, false) }
        let m = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty, !isJunk(m) { return (m, true) }
        return (category.components(separatedBy: "·").last ?? category, true)
    }

    /// ezBookkeeping comment 拆回 note/merchant：
    /// 新顺序「商品 商户」、旧顺序「商户 商品」都靠词表判定，拿不准整串进 note
    static func splitServerComment(_ comment: String) -> (note: String, merchant: String) {
        let parts = comment.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2 else { return (comment, "") }
        let last = parts.last!
        let head = parts.dropLast().joined(separator: " ")
        if classify(last) == .merchantLike, classify(head) != .merchantLike {
            return (head, last)
        }
        let first = parts.first!
        let tail = parts.dropFirst().joined(separator: " ")
        if classify(first) == .merchantLike, classify(tail) == .productLike {
            return (tail, first)
        }
        return (comment, "")
    }

    /// 迁移单行，返回是否改动
    static func migrate(_ tx: inout Tx) -> Bool {
        var changed = false
        let stripped = stripPaymentSuffix(tx.note)
        if stripped != tx.note { tx.note = stripped; changed = true }
        if shouldSwap(merchant: tx.merchant, note: tx.note) {
            swap(&tx.merchant, &tx.note)
            changed = true
        } else if shouldMoveMerchantToNote(merchant: tx.merchant, note: tx.note) {
            tx.note = tx.merchant
            tx.merchant = ""
            changed = true
        }
        return changed
    }
}

extension Tx {
    /// 流水大字：商品总结；note 为空/垃圾时用商户名临时占位（待人工确认），
    /// 不把地址渠道放大字；商户也没有才回退分类末级名
    var displayTitle: String {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty, !TxSemantics.isJunk(n) { return n }
        let m = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty, !TxSemantics.isJunk(m) { return m }
        let leaf = category.components(separatedBy: "·").last ?? category
        return leaf.isEmpty ? "记录" : leaf
    }

    /// 流水小字：分类 · 商户 · 平台（与大字重复的不再出现）
    var displaySubtitle: String {
        var parts = [category]
        let m = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty, m != displayTitle { parts.append(m) }
        let p = platform.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty, p != m { parts.append(p) }
        return parts.joined(separator: " · ")
    }
}
