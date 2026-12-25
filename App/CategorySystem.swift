import SwiftUI
import UIKit

// MARK: - Category Metadata (0.6.0: preserves the user's secondary categories as first-class!)

struct CategoryMeta: Identifiable, Hashable {
    var id: String { "\(type.rawValue):\(name)" }
    let name: String
    let type: TxType
    let group: String
    let symbol: String
    let colorHex: UInt32
    let keywords: [String]

    var color: Color { Color(hex: colorHex) }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

enum CategorySystem {
    // First-class expense categories preserving the user's exact secondary granularity
    // (CATEGORY-ANALYSIS.md + 2026-12-21 15:10 decision).
    static let expenseCatalog: [CategoryMeta] = [
        // 餐饮与零食（三餐分开，零食/水果/烟酒独立）
        CategoryMeta(name: "餐饮·早餐", type: .expense, group: "餐饮与食品", symbol: "sunrise.fill", colorHex: 0xFB923C,
                     keywords: ["早餐", "早饭", "包子", "豆浆", "油条", "煎饼", "粥", "早点"]),
        CategoryMeta(name: "餐饮·午餐", type: .expense, group: "餐饮与食品", symbol: "sun.max.fill", colorHex: 0xF97316,
                     keywords: ["午餐", "午饭", "工作餐", "盒饭", "华莱士"]),
        CategoryMeta(name: "餐饮·晚餐", type: .expense, group: "餐饮与食品", symbol: "moon.stars.fill", colorHex: 0xEA580C,
                     keywords: ["晚餐", "晚饭", "夜宵", "聚餐"]),
        CategoryMeta(name: "餐饮", type: .expense, group: "餐饮与食品", symbol: "fork.knife", colorHex: 0xF59E0B,
                     keywords: ["餐饮", "外卖", "食堂", "火锅", "烧烤", "海底捞", "达美乐", "麻辣烫", "猪脚饭", "卤肉饭", "烤鸭", "胖哥俩", "虾滑", "变蛋", "沙县", "兰州拉面", "猪肝面", "黄焖鸡", "麦当劳", "肯德基", "汉堡王", "必胜客", "瑞幸", "星巴克", "奶茶", "咖啡", "霸王茶姬", "喜茶", "茶百道", "蜜雪冰城", "饭", "面"]),
        CategoryMeta(name: "零食", type: .expense, group: "餐饮与食品", symbol: "takeoutbag.and.cup.and.straw.fill", colorHex: 0xD97706,
                     keywords: ["零食", "好想来", "辣条", "薯片", "糖果", "饼干", "坚果", "雪糕", "冰激淋", "冰淇淋", "甜品", "蛋糕", "面包", "dq", "DQ", "赵一鸣", "零食很忙"]),
        CategoryMeta(name: "水果", type: .expense, group: "餐饮与食品", symbol: "leaf.fill", colorHex: 0x22C55E,
                     keywords: ["水果", "百果园", "鲜丰水果", "苹果", "香蕉", "橙子", "草莓", "西瓜", "车厘子", "葡萄", "芒果"]),
        CategoryMeta(name: "烟酒", type: .expense, group: "餐饮与食品", symbol: "wineglass.fill", colorHex: 0x92400E,
                     keywords: ["烟酒", "香烟", "泰山心悦", "电子烟", "烟弹", "烟油", "悦刻", "啤酒", "白酒", "红酒", "酒吧", "微醺"]),

        // 交通出行（地铁/充电分开）
        CategoryMeta(name: "交通·地铁", type: .expense, group: "交通出行", symbol: "tram.fill", colorHex: 0x1D4ED8,
                     keywords: ["地铁", "记次卡", "乘车码", "轨道交通", "轻轨", "申通地铁"]),
        CategoryMeta(name: "交通·充电", type: .expense, group: "交通出行", symbol: "bolt.car.fill", colorHex: 0x0EA5E9,
                     keywords: ["电动车充电", "充电桩", "小哈换电", "云快充", "特来电", "星星充电", "电瓶车充电", "充电"]),
        CategoryMeta(name: "交通", type: .expense, group: "交通出行", symbol: "car.fill", colorHex: 0x2563EB,
                     keywords: ["打车", "滴滴", "高德打车", "花小猪", "曹操出行", "公交", "哈啰", "青桔", "骑行", "单车", "共享单车", "加油", "停车", "过路费", "ETC", "高铁", "火车", "动车", "机票", "航空", "12306", "出行"]),

        // 购物与日常（数码/服饰、理发/电费分开）
        CategoryMeta(name: "购物", type: .expense, group: "购物与日常", symbol: "bag.fill", colorHex: 0xEC4899,
                     keywords: ["奥乐齐", "ALDI", "盒马", "山姆", "开市客", "Costco", "大润发", "永辉", "沃尔玛", "胖东来", "超市", "淘宝", "天猫", "京东", "拼多多", "闲鱼", "商场", "网购", "名创优品"]),
        CategoryMeta(name: "购物·数码", type: .expense, group: "购物与日常", symbol: "laptopcomputer", colorHex: 0x475569,
                     keywords: ["手机壳", "表带", "typec", "type-c", "iphone", "iPad", "MacBook", "手机", "电脑", "耳机", "AirPods", "键盘", "鼠标", "显示器", "硬盘", "U盘", "充电器", "充电宝", "数据线", "数码", "电子产品", "相机", "钢化膜"]),
        CategoryMeta(name: "购物·服饰", type: .expense, group: "购物与日常", symbol: "tshirt.fill", colorHex: 0xDB2777,
                     keywords: ["北面", "优衣库", "ZARA", "Nike", "Adidas", "耐克", "阿迪", "衣服", "外套", "裤子", "衬衫", "裙子", "鞋", "球鞋", "靴子", "袜子", "内衣", "包包", "帽子", "配饰", "服饰"]),
        CategoryMeta(name: "日常·理发", type: .expense, group: "购物与日常", symbol: "scissors", colorHex: 0xF43F5E,
                     keywords: ["剪头", "理发", "美发", "烫发", "染发", "理发店", "剪发"]),
        CategoryMeta(name: "日常·电费", type: .expense, group: "购物与日常", symbol: "bolt.fill", colorHex: 0xEAB308,
                     keywords: ["电费", "水电费", "国家电网", "南方电网", "缴费电费", "水电煤"]),
        CategoryMeta(name: "日用", type: .expense, group: "购物与日常", symbol: "basket.fill", colorHex: 0x06B6D4,
                     keywords: ["便利店", "罗森", "全家", "711", "7-11", "纸巾", "洗衣液", "洗漱", "日用品", "百货", "垃圾袋", "牙膏", "家居日用"]),
        CategoryMeta(name: "居住", type: .expense, group: "购物与日常", symbol: "house.fill", colorHex: 0x8B5CF6,
                     keywords: ["房租", "租金", "物业", "水费", "燃气", "煤气", "供暖", "维修", "装修", "房贷", "搬家", "中介费", "自如", "链家"]),
        CategoryMeta(name: "通讯", type: .expense, group: "购物与日常", symbol: "antenna.radiowaves.left.and.right", colorHex: 0x0891B2,
                     keywords: ["话费", "流量", "宽带", "网费", "移动", "联通", "电信", "广电", "充值话费", "手机费"]),

        // AI、宠物、成长与生活
        CategoryMeta(name: "AI", type: .expense, group: "科技与工具", symbol: "cpu.fill", colorHex: 0x6366F1,
                     keywords: ["deepseek", "openai", "chatgpt", "claude", "gemini", "qwen", "百炼", "api充值", "ai订阅", "copilot", "cursor", "midjourney"]),
        CategoryMeta(name: "软件", type: .expense, group: "科技与工具", symbol: "app.badge.fill", colorHex: 0x7C3AED,
                     keywords: ["软件", "订阅", "会员", "iCloud", "Apple", "App Store", "云服务器", "服务器", "域名", "云服务", "Notion", "阿里云", "腾讯云", "VPS", "签名证书"]),
        CategoryMeta(name: "宠物", type: .expense, group: "生活与休闲", symbol: "pawprint.fill", colorHex: 0xD97706,
                     keywords: ["宠物", "猫", "狗", "猫粮", "狗粮", "猫砂", "罐头", "驱虫", "疫苗", "绝育", "宠物医保", "兽医", "宠物店", "宠物医院", "寄养"]),
        CategoryMeta(name: "学习·考试", type: .expense, group: "个人与成长", symbol: "graduationcap.fill", colorHex: 0x4F46E5,
                     keywords: ["CKA", "考试费", "考试", "报名费", "认证考试", "考证"]),
        CategoryMeta(name: "学习", type: .expense, group: "个人与成长", symbol: "book.fill", colorHex: 0x4338CA,
                     keywords: ["书店", "买书", "书籍", "图书", "课程", "网课", "培训", "学费", "文具", "资料", "得到", "极客时间"]),
        CategoryMeta(name: "运动", type: .expense, group: "个人与成长", symbol: "figure.run", colorHex: 0x10B981,
                     keywords: ["健身", "健身房", "私教", "游泳", "跑步", "羽毛球", "篮球", "足球", "网球", "瑜伽", "运动", "乐刻", "Keep"]),
        CategoryMeta(name: "美容", type: .expense, group: "个人与成长", symbol: "sparkles", colorHex: 0xEC4899,
                     keywords: ["护肤", "化妆", "洗面奶", "面膜", "防晒", "口红", "香水", "美甲", "医美", "美容", "SPA"]),
        CategoryMeta(name: "医疗", type: .expense, group: "个人与成长", symbol: "cross.case.fill", colorHex: 0xEF4444,
                     keywords: ["医院", "看病", "挂号", "门诊", "急诊", "药房", "药店", "药品", "买药", "体检", "牙科", "拔牙", "眼科", "配镜", "大参林", "益丰"]),
        CategoryMeta(name: "娱乐", type: .expense, group: "生活与休闲", symbol: "gamecontroller.fill", colorHex: 0xA855F7,
                     keywords: ["电影", "影院", "演出", "演唱会", "剧本杀", "密室", "KTV", "网吧", "游戏", "Steam", "Switch", "PSN", "Xbox", "音乐", "视频", "B站", "爱奇艺", "腾讯视频", "网易云", "盲盒"]),
        CategoryMeta(name: "旅行", type: .expense, group: "生活与休闲", symbol: "airplane", colorHex: 0x14B8A6,
                     keywords: ["酒店", "民宿", "旅馆", "住宿", "景点", "门票", "旅游", "旅行", "跟团", "签证", "亚朵", "全季", "华住"]),
        CategoryMeta(name: "人情", type: .expense, group: "生活与休闲", symbol: "gift.fill", colorHex: 0xE11D48,
                     keywords: ["礼物", "送礼", "礼金", "随礼", "份子钱", "请客", "发红包", "孝敬", "生日", "结婚", "人情", "鲜花"]),
        CategoryMeta(name: "其他", type: .expense, group: "科技与工具", symbol: "square.grid.2x2.fill", colorHex: 0x64748B,
                     keywords: [])
    ]

    // 5 income categories
    static let incomeCatalog: [CategoryMeta] = [
        CategoryMeta(name: "工资", type: .income, group: "收入", symbol: "banknote.fill", colorHex: 0x16A34A,
                     keywords: ["工资", "薪水", "薪资", "发薪", "月薪", "兼职", "劳务", "公积金提取", "公积金"]),
        CategoryMeta(name: "奖金", type: .income, group: "收入", symbol: "star.circle.fill", colorHex: 0xF59E0B,
                     keywords: ["奖金", "年终奖", "绩效", "提成", "津贴", "补贴", "奖励"]),
        CategoryMeta(name: "理财", type: .income, group: "收入", symbol: "chart.line.uptrend.xyaxis", colorHex: 0x0EA5E9,
                     keywords: ["理财", "利息", "分红", "基金", "股票", "收益", "余额宝", "零钱通"]),
        CategoryMeta(name: "红包", type: .income, group: "收入", symbol: "envelope.fill", colorHex: 0xEF4444,
                     keywords: ["红包", "礼金", "压岁钱", "微信红包", "支付宝红包", "收红包"]),
        CategoryMeta(name: "其他", type: .income, group: "收入", symbol: "plus.circle.fill", colorHex: 0x64748B,
                     keywords: ["其他收入", "报销", "退款", "闲置", "二手", "回收", "学生认证"])
    ]

    static let defaultExpenseNames: [String] = expenseCatalog.map(\.name)
    static let defaultIncomeNames: [String] = incomeCatalog.map(\.name)

    /// New first-class secondary categories added in 0.6.0 (migrated into existing UserDefaults lists).
    static let secondaryCategoriesV060: [String] = [
        "餐饮·早餐", "餐饮·午餐", "餐饮·晚餐",
        "零食", "水果", "烟酒",
        "交通·地铁", "交通·充电",
        "购物·数码", "购物·服饰",
        "日常·理发", "日常·电费",
        "学习·考试", "AI"
    ]

    private static let legacyMeta: [String: (symbol: String, colorHex: UInt32)] = [
        "报销": ("doc.text.fill", 0x0D9488),
        "退款": ("arrow.uturn.backward.circle.fill", 0x0284C7),
        "其他收入": ("plus.circle.fill", 0x64748B),
        "数码": ("laptopcomputer", 0x475569),
        "服饰": ("tshirt.fill", 0xDB2777),
        "各种欠款": ("creditcard.fill", 0x64748B)
    ]

    private static let fallbackPalette: [UInt32] = [
        0x2563EB, 0x0D9488, 0xD97706, 0x7C3AED, 0xDB2777, 0x059669, 0xEA580C, 0x4F46E5
    ]

    private static let recentExpenseKey = "recentExpenseCategories"
    private static let recentIncomeKey = "recentIncomeCategories"
    private static let migrationV060Key = "categorySystemMigrated_v060"

    /// One-time migration adding the user's secondary categories to persisted customExpenseCategories
    /// without removing any user-added category names.
    static func migrateCategoriesIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migrationV060Key) else { return }
        if var existing = defaults.stringArray(forKey: CategoryStore.expenseKey) {
            for cat in secondaryCategoriesV060 where !existing.contains(cat) {
                existing.append(cat)
            }
            // Keep canonical ordering for known categories while preserving custom additions at the end.
            let canonicalSet = Set(defaultExpenseNames)
            let ordered = defaultExpenseNames.filter { existing.contains($0) }
            let extras = existing.filter { !canonicalSet.contains($0) }
            defaults.set(ordered + extras, forKey: CategoryStore.expenseKey)
        }
        defaults.set(true, forKey: migrationV060Key)
    }

    static func catalog(for type: TxType) -> [CategoryMeta] {
        type == .expense ? expenseCatalog : incomeCatalog
    }

    static func meta(for rawName: String, type: TxType? = nil) -> CategoryMeta? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let type {
            let norm = normalize(name, type: type)
            if let hit = catalog(for: type).first(where: { $0.name == norm || $0.name == name }) {
                return hit
            }
            return nil
        }
        if let hit = expenseCatalog.first(where: { $0.name == name }) { return hit }
        if let hit = incomeCatalog.first(where: { $0.name == name }) { return hit }
        let norm = normalize(name, type: nil)
        if let hit = expenseCatalog.first(where: { $0.name == norm }) { return hit }
        if let hit = incomeCatalog.first(where: { $0.name == norm }) { return hit }
        return nil
    }

    static func icon(for rawName: String, type: TxType? = nil) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom = CategoryAppearanceStore.shared.entry(for: trimmed, type: type), UIImage(systemName: custom.symbol) != nil { return custom.symbol }
        if trimmed == "日常" { return "basket.fill" }
        if let m = meta(for: trimmed, type: type) { return m.symbol }
        if let legacy = legacyMeta[trimmed] { return legacy.symbol }
        return "tag.fill"
    }

    static func color(for rawName: String, type: TxType? = nil) -> Color {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = meta(for: trimmed, type: type) { return m.color }
        if let legacy = legacyMeta[trimmed] { return Color(hex: legacy.colorHex) }
        let hash = trimmed.unicodeScalars.reduce(UInt32(0)) { ($0 &* 31) &+ $1.value }
        return Color(hex: fallbackPalette[Int(hash) % fallbackPalette.count])
    }

    static func group(for rawName: String, type: TxType) -> String {
        meta(for: rawName, type: type)?.group ?? (type == .expense ? "自定义" : "收入")
    }

    /// Preserves the user's secondary categories (NEVER merges 零食/水果/烟酒/三餐 into 餐饮,
    /// 地铁/充电 into 交通, 数码/服饰 into 购物, 理发/电费 into 日常, AI into 软件, 宠物 into 医疗).
    static func normalize(_ raw: String, type: TxType? = nil) -> String {
        let c = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "· ", with: "·")
            .replacingOccurrences(of: " ·", with: "·")
        guard !c.isEmpty else { return "其他" }
        // Saved custom category keys take precedence over keyword aliases.
        let customKey = type == .income ? CategoryStore.incomeKey : CategoryStore.expenseKey
        if UserDefaults.standard.stringArray(forKey: customKey)?.contains(c) == true { return c }
        if c.contains("·") { return c }

        if type == .income {
            if incomeCatalog.contains(where: { $0.name == c }) { return c }
            switch c {
            case "其他收入": return "其他"
            case "薪水", "薪资", "发薪", "月薪", "兼职", "劳务", "工资薪金", "公积金", "公积金提取": return "工资"
            case "年终奖", "绩效", "提成", "津贴", "补贴", "奖励": return "奖金"
            case "利息", "分红", "基金", "股票", "收益", "投资", "投资理财": return "理财"
            case "礼金", "压岁钱", "转账红包", "收红包", "微信红包": return "红包"
            case "报销", "退款": return "其他"
            default:
                for m in incomeCatalog where m.name != "其他" {
                    if m.keywords.contains(where: { c.localizedCaseInsensitiveContains($0) }) { return m.name }
                }
                return c
            }
        }

        // Exact hit on canonical expense (or income when type == nil) names FIRST
        if expenseCatalog.contains(where: { $0.name == c }) { return c }
        if type == nil && incomeCatalog.contains(where: { $0.name == c }) { return c }

        // Handle alternative hyphen/slash separators for secondary categories
        let unified = c
            .replacingOccurrences(of: "-", with: "·")
            .replacingOccurrences(of: "/", with: "·")
            .replacingOccurrences(of: " ", with: "")
        if expenseCatalog.contains(where: { $0.name == unified }) { return unified }

        // Explicit mapping that PRESERVES secondary granularity!
        switch c.lowercased() {
        // Meals stay split!
        case "早餐", "早饭", "早点", "餐饮早餐": return "餐饮·早餐"
        case "午餐", "午饭", "餐饮午餐": return "餐饮·午餐"
        case "晚餐", "晚饭", "餐饮晚餐": return "餐饮·晚餐"
        case "外卖", "聚餐", "餐饮美食", "食品酒饮", "三餐", "夜宵", "食堂": return "餐饮"
        // Independent food/drink/smoke categories!
        case "零食", "甜品", "雪糕", "冰激淋", "冰淇淋", "糖果", "薯片", "休闲零食": return "零食"
        case "水果", "鲜果", "果切": return "水果"
        case "烟酒", "香烟", "电子烟", "烟", "酒", "酒水": return "烟酒"
        // Transport subcategories stay split!
        case "地铁", "交通地铁", "记次卡", "轨道交通": return "交通·地铁"
        case "充电", "电动车充电", "交通充电", "充电桩": return "交通·充电"
        case "公交", "打车", "滴滴", "加油", "停车", "高铁", "火车", "机票", "骑行", "交通出行", "交通工具", "出行": return "交通"
        // Shopping subcategories stay split!
        case "数码", "购物数码", "手机", "电脑", "耳机", "键盘", "电子产品", "数码产品", "数码电器", "相机", "平板": return "购物·数码"
        case "服饰", "购物服饰", "衣服", "鞋", "靴", "鞋帽", "箱包", "包包", "服装饰品", "服饰装扮", "服装", "内衣": return "购物·服饰"
        case "家居", "电器", "家具", "网购", "购物消费", "淘宝购物", "超市": return "购物"
        // Daily subcategories stay split!
        case "理发", "剪头", "日常理发", "美发", "美容美发", "剪发": return "日常·理发"
        case "电费", "水电费", "日常电费", "水电", "水电煤": return "日常·电费"
        case "日用品", "百货", "日常", "居家日用", "日用百货", "生活日用", "家政": return "日用"
        // Independent AI, Pet, Exam categories!
        case "ai", "人工智能", "ai订阅", "大模型": return "AI"
        case "宠物", "猫粮", "狗粮", "猫砂", "兽医", "宠物服务", "宠物医疗", "宠物医保", "绝育", "疫苗": return "宠物"
        case "考试", "学习考试", "考试费", "cka", "考证": return "学习·考试"
        // Remaining canonical categories
        case "护肤", "化妆", "美妆", "个护", "美容个护": return "美容"
        case "健身", "游泳", "跑步", "球类", "体育", "运动健身", "瑜伽": return "运动"
        case "房租", "租金", "物业", "水费", "燃气", "房屋", "住房", "房贷", "住房物业": return "居住"
        case "话费", "网费", "宽带", "流量", "通讯物流", "充值缴费", "手机费": return "通讯"
        case "药品", "看病", "挂号", "体检", "牙科", "医疗健康", "保健", "医药": return "医疗"
        case "书籍", "图书", "课程", "学费", "培训", "文具", "文化教育", "教育", "教育培训": return "学习"
        case "电影", "游戏", "演出", "ktv", "视频", "音乐", "休闲娱乐", "娱乐休闲", "文化娱乐": return "娱乐"
        case "酒店", "民宿", "旅游", "景点", "门票", "差旅", "度假", "住宿": return "旅行"
        case "礼金", "随礼", "请客", "礼物", "送礼", "红包支出", "转账红包", "人情往来", "社交", "亲友", "孝敬", "母婴亲子": return "人情"
        case "软件服务", "订阅", "会员", "云服务", "服务器", "app", "数字服务", "商业服务", "api": return "软件"
        case "其他收入", "报销", "退款": return "其他"
        default:
            break
        }

        // Preserve any exact match inside parenthesized/compound label without flattening secondary categories
        for m in expenseCatalog where m.name != "其他" {
            if c.localizedCaseInsensitiveContains(m.name) {
                return m.name
            }
        }
        if type == nil {
            for m in incomeCatalog where m.name != "其他" {
                if c.localizedCaseInsensitiveContains(m.name) {
                    return m.name
                }
            }
        }
        // Exact catalog-keyword label (e.g. 手机壳, 北面 from AI/platform) maps to
        // its category. Exact match only: substring keyword guessing stays in
        // fallbackKeywordGuess so arbitrary labels are never silently refiled.
        for m in expenseCatalog where m.name != "其他" {
            if m.keywords.contains(where: { $0.caseInsensitiveCompare(c) == .orderedSame }) {
                return m.name
            }
        }
        return c
    }

    static func guessCategory(
        merchant: String,
        text: String,
        rawPlatformCategory: String = "",
        type: TxType,
        date: Date = Date()
    ) -> String {
        let res = CategoryResolver.resolve(
            merchant: merchant,
            product: text,
            note: "",
            platform: "",
            rawPlatformCategory: rawPlatformCategory,
            type: type,
            date: date,
            userRules: CategoryRuleStore.shared.activeRules
        )
        return res.category
    }

    /// Fallback keyword guess (used internally by CategoryResolver after rule/supermarket/preset checks).
    static func fallbackKeywordGuess(merchant: String, text: String, rawPlatformCategory: String = "", type: TxType) -> String {
        if !rawPlatformCategory.isEmpty {
            let norm = normalize(rawPlatformCategory, type: type)
            let valid = catalog(for: type).map(\.name)
            if valid.contains(norm) && norm != "其他" {
                return norm
            }
        }
        let hay = "\(merchant) \(text) \(rawPlatformCategory)"
        let ordered: [CategoryMeta] = type == .income ? incomeCatalog : [
            expenseCatalog.first { $0.name == "AI" },
            expenseCatalog.first { $0.name == "宠物" },
            expenseCatalog.first { $0.name == "学习·考试" },
            expenseCatalog.first { $0.name == "日常·理发" },
            expenseCatalog.first { $0.name == "日常·电费" },
            expenseCatalog.first { $0.name == "交通·地铁" },
            expenseCatalog.first { $0.name == "交通·充电" },
            expenseCatalog.first { $0.name == "购物·数码" },
            expenseCatalog.first { $0.name == "购物·服饰" },
            expenseCatalog.first { $0.name == "零食" },
            expenseCatalog.first { $0.name == "水果" },
            expenseCatalog.first { $0.name == "烟酒" },
            expenseCatalog.first { $0.name == "软件" },
            expenseCatalog.first { $0.name == "医疗" },
            expenseCatalog.first { $0.name == "旅行" },
            expenseCatalog.first { $0.name == "运动" },
            expenseCatalog.first { $0.name == "美容" },
            expenseCatalog.first { $0.name == "通讯" },
            expenseCatalog.first { $0.name == "居住" },
            expenseCatalog.first { $0.name == "学习" },
            expenseCatalog.first { $0.name == "人情" },
            expenseCatalog.first { $0.name == "娱乐" },
            expenseCatalog.first { $0.name == "交通" },
            expenseCatalog.first { $0.name == "餐饮·早餐" },
            expenseCatalog.first { $0.name == "餐饮·午餐" },
            expenseCatalog.first { $0.name == "餐饮·晚餐" },
            expenseCatalog.first { $0.name == "餐饮" },
            expenseCatalog.first { $0.name == "日用" },
            expenseCatalog.first { $0.name == "购物" },
        ].compactMap { $0 }

        for meta in ordered where meta.name != "其他" {
            if meta.keywords.contains(where: { hay.localizedCaseInsensitiveContains($0) }) {
                return meta.name
            }
        }
        return "其他"
    }

    // MARK: - Recent / Frequent Categories

    static func recordRecent(_ category: String, type: TxType) {
        let norm = normalize(category, type: type)
        guard !norm.isEmpty else { return }
        let key = type == .expense ? recentExpenseKey : recentIncomeKey
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        list.removeAll { $0 == norm }
        list.insert(norm, at: 0)
        if list.count > 14 { list = Array(list.prefix(14)) }
        UserDefaults.standard.set(list, forKey: key)
    }

    /// Returns ALL available categories ordered stably by historical usage frequency (last 90 days)
    /// followed by saved recents and canonical catalog order. Never mutates on tap.
    static func stableOrderedCategories(available: [String], type: TxType, txs: [Tx]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func appendIfValid(_ raw: String) {
            let norm = normalize(raw, type: type)
            guard available.contains(norm), seen.insert(norm).inserted else { return }
            result.append(norm)
        }

        let cutoff = Calendar.current.date(byAdding: .day, value: -90, to: Date()) ?? Date.distantPast
        let freq = Dictionary(
            grouping: txs.filter { $0.type == type && $0.date >= cutoff },
            by: { normalize($0.category, type: type) }
        )
        .mapValues(\.count)
        .sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            let li = available.firstIndex(of: lhs.key) ?? Int.max
            let ri = available.firstIndex(of: rhs.key) ?? Int.max
            return li < ri
        }
        for (cat, _) in freq {
            appendIfValid(cat)
        }

        let defaults = type == .expense
            ? ["餐饮·午餐", "餐饮·晚餐", "餐饮·早餐", "交通·地铁", "购物", "零食", "水果", "烟酒"]
            : ["工资", "奖金", "理财", "红包", "其他"]
        for c in defaults { appendIfValid(c) }
        for c in available { appendIfValid(c) }
        return result
    }

    static func quickCategories(available: [String], type: TxType, txs: [Tx], limit: Int = 7) -> [String] {
        let ordered = stableOrderedCategories(available: available, type: type, txs: txs)
        if ordered.count <= limit { return ordered }
        return Array(ordered.prefix(limit))
    }

    static func grouped(available: [String], type: TxType) -> [(group: String, items: [String])] {
        let groupOrder: [String] = type == .expense
            ? ["餐饮与食品", "交通出行", "购物与日常", "科技与工具", "个人与成长", "生活与休闲", "自定义"]
            : ["收入", "自定义"]
        var map: [String: [String]] = [:]
        for name in available {
            let g = group(for: name, type: type)
            map[g, default: []].append(name)
        }
        var out: [(group: String, items: [String])] = []
        for g in groupOrder {
            if let items = map[g], !items.isEmpty {
                out.append((g, items))
            }
        }
        for (g, items) in map where !groupOrder.contains(g) && !items.isEmpty {
            out.append((g, items))
        }
        return out
    }
}

// MARK: - Reusable Category UI

struct CategoryIconBadge: View {
    let category: String
    var type: TxType? = nil
    var size: CGFloat = 36

    @ObservedObject private var appearance = CategoryAppearanceStore.shared

    var body: some View {
        let color = CategorySystem.color(for: category, type: type)
        let symbol = CategorySystem.icon(for: category, type: type)
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.14), in: Circle())
    }
}

/// Compact selector showing frequent categories in a FROZEN stable order plus an "全部分类" entry.
/// Tapping any category NEVER reorders the grid or jumps the selected item to index 0.
struct CompactCategorySelector: View {
    @EnvironmentObject private var store: LedgerStore
    @Binding var selection: String
    let type: TxType
    var maxQuickCount: Int = 7
    @State private var showAllPicker = false
    @State private var frozen: [String] = []
    @State private var frozenType: TxType?
    @State private var availableSnapshot: [String] = []

    var body: some View {
        let available = store.categories(for: type)
        let ordered = frozenType == type && availableSnapshot == available && !frozen.isEmpty
            ? frozen : CategorySystem.stableOrderedCategories(available: available, type: type, txs: store.txs)
        VStack(spacing: 8) {
            HierarchicalCategoryGrid(categories: ordered, type: type, selection: $selection, familyLimit: maxQuickCount)
            Button { showAllPicker = true } label: {
                Label("全部分类", systemImage: "square.grid.2x2")
                    .font(.caption).frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderless)
        }
        .onAppear { snapshot(available) }
        .onChange(of: type) { _, _ in snapshot(available) }
        .onChange(of: available) { _, next in snapshot(next) }
        .sheet(isPresented: $showAllPicker) { CategoryPickerSheet(type: type, selection: $selection) }
    }

    private func snapshot(_ available: [String]) {
        guard frozenType != type || availableSnapshot != available || frozen.isEmpty else { return }
        frozen = CategorySystem.stableOrderedCategories(available: available, type: type, txs: store.txs)
        frozenType = type
        availableSnapshot = available
    }
}

/// Inline row form of the category selector for dense Forms (ConfirmBill / EditTx / Recurring).
struct CompactCategoryPickerRow: View {
    @EnvironmentObject private var store: LedgerStore
    @Binding var selection: String
    let type: TxType

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("分类")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    CategoryIconBadge(category: selection, type: type, size: 22)
                    Text(CategoryHierarchy.displayPath(selection, type: type))
                        .font(.subheadline.weight(.semibold))
                }
            }
            CompactCategorySelector(selection: $selection, type: type, maxQuickCount: 7)
        }
        .padding(.vertical, 2)
    }
}

/// Searchable, grouped subpage displaying all categories for the given transaction type.
struct CategoryPickerSheet: View {
    @EnvironmentObject private var store: LedgerStore
    @Environment(\.dismiss) private var dismiss

    let type: TxType
    @Binding var selection: String
    @State private var searchText = ""

    var body: some View {
        let available = store.categories(for: type)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [String] = q.isEmpty
            ? available
            : available.filter { name in
                if name.localizedCaseInsensitiveContains(q) { return true }
                if let meta = CategorySystem.meta(for: name, type: type) {
                    return meta.keywords.contains { $0.localizedCaseInsensitiveContains(q) }
                }
                return false
            }
        NavigationStack {
            List {
                Section {
                    HierarchicalCategoryGrid(categories: filtered, type: type, selection: $selection)
                        .padding(.vertical, 8)
                }
            }
            .listStyle(.insetGrouped)
            .appGlassListCanvas()
            .navigationTitle("选择\(type.rawValue)分类")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索分类")
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .onChange(of: selection) { _, _ in dismiss() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
