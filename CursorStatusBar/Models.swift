import Foundation

// 最多两个 Cursor 账号：主号 / 副号
enum CursorAccountSlot: String, CaseIterable, Identifiable {
    case primary
    case secondary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .primary: return String(localized: "Account 1")
        case .secondary: return String(localized: "Account 2")
        }
    }

    // TokenStore / credentials.json 里的 key
    var tokenAccount: String {
        switch self {
        case .primary: return "cursor.token"
        case .secondary: return "cursor.token.2"
        }
    }

    var configDirAccount: String {
        switch self {
        case .primary: return "cursor.configDir"
        case .secondary: return "cursor.configDir.2"
        }
    }

    var emailAccount: String {
        switch self {
        case .primary: return "cursor.email"
        case .secondary: return "cursor.email.2"
        }
    }
}

// 旧套餐拆 Auto/API；融合套餐只有总用量百分比
enum CursorPlanKind: String, Equatable {
    case classic
    case unified
}

struct PeriodUsage: Equatable {
    var autoPercentUsed: Double = 0
    var apiPercentUsed: Double = 0
    var totalPercentUsed: Double?
    var remaining: Double?
    var limit: Double?
    var ondUsedCents: Int = 0
    var ondLimitCents: Int = 0
    var ondValid: Bool = false
    var billingCycleEnd: Date?
    // 解析接口后标记，UI 按此切换 Auto/API 或 Included
    var planKind: CursorPlanKind = .classic

    // Auto / 融合 Included 剩余百分比，给状态栏圆环用
    var autoRemaining: Int { clamp(100 - autoPercentUsed) }
    var apiRemaining: Int { clamp(100 - apiPercentUsed) }

    // On-demand 剩余百分比（有额度上限时才有意义）
    var ondRemaining: Int? {
        guard ondValid, ondLimitCents > 0 else { return nil }
        let usedPct = Double(ondUsedCents) / Double(ondLimitCents) * 100
        return clamp(100 - usedPct)
    }

    // 金额展示，例如 $2/$30；没有上限时只显示已用
    var ondLabel: String? {
        guard ondValid else { return nil }
        let used = Self.dollar(ondUsedCents)
        guard ondLimitCents > 0 else { return used }
        return "\(used)/\(Self.dollar(ondLimitCents))"
    }

    // 整美元不带小数，有分才保留两位
    private static func dollar(_ cents: Int) -> String {
        if cents % 100 == 0 {
            return "$\(cents / 100)"
        }
        return String(format: "$%.2f", Double(cents) / 100.0)
    }

    var resetLabel: String? {
        guard let end = billingCycleEnd else { return nil }
        return Self.resetText(until: end, grok: false)
    }

    // 重置时刻写到几时几分，并给出剩余的天 / 小时 / 分钟
    static func resetText(until end: Date, grok: Bool) -> String {
        let when = clockText(from: end)
        let left = remainingText(until: end)
        if grok {
            return String(format: String(localized: "Grok resets %1$@ · %2$@"), when, left)
        }
        return String(format: String(localized: "Resets %1$@ · %2$@"), when, left)
    }

    private static func clockText(from date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = .current
        fmt.timeZone = .current
        // yMMMdHm：本地日期 + 24 小时制的时和分（中文如 2026年11月28日 14:32）
        fmt.setLocalizedDateFormatFromTemplate("yMMMdHm")
        return fmt.string(from: date)
    }

    private static func remainingText(until end: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(now)))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 {
            return String(format: String(localized: "%lldd %lldh %lldm left"), days, hours, minutes)
        }
        if hours > 0 {
            return String(format: String(localized: "%lldh %lldm left"), hours, minutes)
        }
        return String(format: String(localized: "%lldm left"), minutes)
    }

    private func clamp(_ value: Double) -> Int {
        Int(min(100, max(0, value)).rounded())
    }
}

// Grok Bot 周用量（DashboardService GetSandUsageStatus）；无额度时不展示
struct GrokBotUsage: Equatable {
    var percentUsed: Double
    var resetAt: Date?
    var planLabel: String?

    // 与 Auto/API 一致：进度条按剩余百分比
    var remaining: Int {
        Int(min(100, max(0, 100 - percentUsed)).rounded())
    }

    var resetLabel: String? {
        guard let end = resetAt else { return nil }
        return PeriodUsage.resetText(until: end, grok: true)
    }
}

struct UsageEvent: Identifiable, Equatable {
    var id: String { "\(timestamp.timeIntervalSince1970)-\(model)-\(totalTokens)" }
    var timestamp: Date
    var model: String
    var kind: String
    var inputTokens: Int
    var outputTokens: Int
    var cacheWriteTokens: Int
    var cacheReadTokens: Int
    var totalCents: Double
    var chargedCents: Double

    var totalTokens: Int { inputTokens + outputTokens + cacheWriteTokens + cacheReadTokens }
    // 兼容旧 kind 与 Connect 枚举名 USAGE_EVENT_KIND_INCLUDED_IN_*
    var isIncluded: Bool { kind.uppercased().contains("INCLUDED") }
    var chartCents: Double { totalCents > 0 ? totalCents : chargedCents }

    var tokensLabel: String { TokenFormat.label(totalTokens) }
}

enum TokenFormat {
    static func label(_ n: Int) -> String {
        let d = Double(n)
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(n)"
    }
}

struct ChartBar: Identifiable {
    var id: String
    var xIndex: Int
    var axisLabel: String
    var hoverTitle: String
    var tokens: Int
    var tokensLabel: String { TokenFormat.label(tokens) }
    // 分类轴用，保证柱宽 ratio 生效
    var category: String { String(format: "%03d", xIndex) }
}

enum ChartRange: String, CaseIterable, Identifiable {
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"
    var id: String { rawValue }
}
