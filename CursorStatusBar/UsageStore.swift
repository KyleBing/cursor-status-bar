import Foundation
import Combine

@MainActor
final class UsageStore: ObservableObject {
    // 当前面板选中的账号（图表 / Last usage / token 编辑）
    @Published var activeSlot: CursorAccountSlot = .primary {
        didSet {
            guard oldValue != activeSlot else { return }
            publishActiveSlot()
        }
    }

    // 两个账号的周期用量（菜单栏双扇形直接读）
    @Published var primaryUsage: PeriodUsage?
    @Published var secondaryUsage: PeriodUsage?
    @Published var primaryEmail: String?
    @Published var secondaryEmail: String?
    @Published var primaryHasToken = false
    @Published var secondaryHasToken = false
    @Published var primaryError: String?
    @Published var secondaryError: String?
    @Published var primaryUpdated: Date?
    @Published var secondaryUpdated: Date?
    @Published var primaryLoading = false
    @Published var secondaryLoading = false

    // 以下字段跟随 activeSlot，供现有面板逻辑复用
    @Published var usage: PeriodUsage?
    @Published var grokBot: GrokBotUsage?
    @Published var lastEvents: [UsageEvent] = []
    @Published var chartBars: [ChartBar] = []
    @Published var chartRange: ChartRange = .hours24
    @Published var errorMessage: String?
    @Published var isLoading = false
    @Published var isChartLoading = false
    @Published var hasToken = false
    @Published var lastUpdated: Date?
    @Published var chartLastUpdated: Date?

    // 菜单栏外圈 API / Ond 柱，默认关闭；双账号时菜单栏仍画两个扇形
    @Published var showExtraRings: Bool = false {
        didSet { UserDefaults.standard.set(showExtraRings, forKey: Self.extraRingsKey) }
    }

    private static let extraRingsKey = "showExtraStatusRings"
    private static let activeSlotKey = "activeCursorAccountSlot"

    private let api = CursorAPI()
    private var runtimes: [CursorAccountSlot: SlotRuntime] = [
        .primary: SlotRuntime(),
        .secondary: SlotRuntime()
    ]
    private var timer: Timer?

    // 是否配置了第二个账号
    var hasSecondaryAccount: Bool { secondaryHasToken }

    // 菜单栏要不要画双扇形
    var showsDualPies: Bool { primaryHasToken && secondaryHasToken }

    func usage(for slot: CursorAccountSlot) -> PeriodUsage? {
        slot == .primary ? primaryUsage : secondaryUsage
    }

    func email(for slot: CursorAccountSlot) -> String? {
        slot == .primary ? primaryEmail : secondaryEmail
    }

    func hasToken(for slot: CursorAccountSlot) -> Bool {
        slot == .primary ? primaryHasToken : secondaryHasToken
    }

    func error(for slot: CursorAccountSlot) -> String? {
        slot == .primary ? primaryError : secondaryError
    }

    func configDir(for slot: CursorAccountSlot) -> String {
        TokenStore.loadConfigDir(slot: slot)
            ?? (slot == .primary ? CursorLocalToken.defaultConfigRoot.path : "")
    }

    private func chartStaleInterval(for range: ChartRange) -> TimeInterval {
        switch range {
        case .hours24: return 30 * 60
        case .days7, .days30: return 12 * 60 * 60
        }
    }

    init() {
        showExtraRings = UserDefaults.standard.bool(forKey: Self.extraRingsKey)
        if let raw = UserDefaults.standard.string(forKey: Self.activeSlotKey),
           let slot = CursorAccountSlot(rawValue: raw) {
            activeSlot = slot
        }
        primaryEmail = TokenStore.loadEmail(slot: .primary)
        secondaryEmail = TokenStore.loadEmail(slot: .secondary)
        primaryHasToken = TokenStore.load(slot: .primary)?.isEmpty == false
        secondaryHasToken = TokenStore.load(slot: .secondary)?.isEmpty == false
        hasToken = hasToken(for: activeSlot)

        importFromCursorIfNeeded(slot: .primary)
        // 副号：有保存的配置目录但还没 token 时自动导入
        if !secondaryHasToken, let dir = TokenStore.loadConfigDir(slot: .secondary), !dir.isEmpty {
            _ = importToken(slot: .secondary, configPath: dir)
        }

        Task { await refreshPeriod(forceAuth: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshPeriod()
            }
        }
    }

    // MARK: - Import / token

    func importFromCursorIfNeeded(slot: CursorAccountSlot = .primary) {
        if TokenStore.load(slot: slot)?.isEmpty == false {
            _ = unwrapPersistedTokenIfNeeded(slot: slot)
            return
        }
        let path = TokenStore.loadConfigDir(slot: slot)
        let result: Result<CursorLocalToken.LocalProfile, CursorLocalToken.ImportError>
        if let path, !path.isEmpty {
            result = CursorLocalToken.readLocalProfile(configPath: path)
        } else if slot == .primary {
            result = CursorLocalToken.readLocalProfile()
        } else {
            return
        }
        if case .success(let profile) = result {
            persistProfile(profile, slot: slot)
        }
    }

    @discardableResult
    func importTokenFromCursor(slot: CursorAccountSlot? = nil) -> String? {
        let target = slot ?? activeSlot
        let path = TokenStore.loadConfigDir(slot: target)
        return importToken(slot: target, configPath: path)
    }

    @discardableResult
    func importToken(slot: CursorAccountSlot, configPath: String?) -> String? {
        let result: Result<CursorLocalToken.LocalProfile, CursorLocalToken.ImportError>
        if let configPath, !configPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result = CursorLocalToken.readLocalProfile(configPath: configPath)
        } else if slot == .primary {
            result = CursorLocalToken.readLocalProfile()
        } else {
            errorMessage = CursorLocalToken.ImportError.dbMissing.localizedDescription
            setError(CursorLocalToken.ImportError.dbMissing.localizedDescription, slot: slot)
            return nil
        }
        switch result {
        case .success(let profile):
            if let configPath, !configPath.isEmpty {
                TokenStore.saveConfigDir(configPath, slot: slot)
            } else {
                TokenStore.saveConfigDir(profile.configRoot.path, slot: slot)
            }
            persistProfile(profile, slot: slot)
            return profile.token
        case .failure(let err):
            errorMessage = err.localizedDescription
            setError(err.localizedDescription, slot: slot)
            return nil
        }
    }

    func applyConfigDir(_ path: String, slot: CursorAccountSlot) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            TokenStore.deleteConfigDir(slot: slot)
        } else {
            TokenStore.saveConfigDir(trimmed, slot: slot)
        }
    }

    func applyToken(_ raw: String, slot: CursorAccountSlot? = nil) {
        let target = slot ?? activeSlot
        let usable: String
        switch CursorLocalToken.unwrapStored(raw) {
        case .success(let token):
            usable = token
        case .failure(let err):
            errorMessage = err.localizedDescription
            setError(err.localizedDescription, slot: target)
            return
        }
        TokenStore.save(usable, slot: target)
        setHasToken(true, slot: target)
        clearRuntime(slot: target)
        if activeSlot == target {
            errorMessage = nil
            hasToken = true
        }
        Task { await refreshPeriod(slot: target, forceAuth: true) }
    }

    func clearAccount(_ slot: CursorAccountSlot) {
        TokenStore.delete(slot: slot)
        TokenStore.deleteConfigDir(slot: slot)
        clearRuntime(slot: slot)
        setUsage(nil, slot: slot)
        setGrok(nil, slot: slot)
        setEmail(nil, slot: slot)
        setHasToken(false, slot: slot)
        setError(nil, slot: slot)
        setUpdated(nil, slot: slot)
        if activeSlot == slot {
            publishActiveSlot()
        }
    }

    private func persistProfile(_ profile: CursorLocalToken.LocalProfile, slot: CursorAccountSlot) {
        TokenStore.save(profile.token, slot: slot)
        if let email = profile.email {
            TokenStore.saveEmail(email, slot: slot)
            setEmail(email, slot: slot)
        }
        setHasToken(true, slot: slot)
        if activeSlot == slot {
            hasToken = true
        }
    }

    // MARK: - Refresh

    func refreshPeriod(forceAuth: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for slot in CursorAccountSlot.allCases {
                group.addTask { @MainActor in
                    await self.refreshPeriod(slot: slot, forceAuth: forceAuth)
                }
            }
        }
        publishActiveSlot()
    }

    func refreshPeriod(slot: CursorAccountSlot, forceAuth: Bool = false) async {
        guard let stored = TokenStore.load(slot: slot), !stored.isEmpty else {
            setHasToken(false, slot: slot)
            setUsage(nil, slot: slot)
            setGrok(nil, slot: slot)
            if slot == activeSlot {
                hasToken = false
                usage = nil
                grokBot = nil
                errorMessage = CursorAPIError.missingToken.localizedDescription
            }
            // 副号没 token 不算错误
            if slot == .primary {
                setError(CursorAPIError.missingToken.localizedDescription, slot: slot)
            } else {
                setError(nil, slot: slot)
            }
            return
        }

        let token: String
        switch CursorLocalToken.unwrapStored(stored) {
        case .success(let plain):
            if plain != stored { TokenStore.save(plain, slot: slot) }
            token = plain
        case .failure(let err):
            setHasToken(true, slot: slot)
            setError(err.localizedDescription, slot: slot)
            if slot == activeSlot {
                hasToken = true
                errorMessage = err.localizedDescription
            }
            return
        }

        setHasToken(true, slot: slot)
        guard let resolved = CursorCookie.resolve(token) else {
            setError(CursorAPIError.badCookie.localizedDescription, slot: slot)
            if slot == activeSlot {
                errorMessage = CursorAPIError.badCookie.localizedDescription
            }
            return
        }

        var runtime = runtimes[slot] ?? SlotRuntime()
        runtime.auth = resolved
        setLoading(true, slot: slot)
        defer { setLoading(false, slot: slot) }

        do {
            if forceAuth || runtime.userId == 0 {
                do {
                    runtime.userId = try await api.authMe(auth: resolved)
                } catch {
                    if case .cookie = resolved { throw error }
                    runtime.userId = 0
                }
            }
            let period = try await api.periodUsage(auth: resolved)
            let grok = await api.grokBotUsage(auth: resolved)
            setUsage(period, slot: slot)
            setGrok(grok, slot: slot)
            setError(nil, slot: slot)
            setUpdated(Date(), slot: slot)
            runtimes[slot] = runtime
            if slot == activeSlot {
                usage = period
                grokBot = grok
                errorMessage = nil
                lastUpdated = Date()
            }
        } catch {
            setError(error.localizedDescription, slot: slot)
            if slot == activeSlot {
                errorMessage = error.localizedDescription
            }
            runtimes[slot] = runtime
        }
    }

    func refreshDetails(forceChart: Bool = false) async {
        await refreshPeriod(slot: activeSlot)
        await refreshLast()
        if usage?.planKind == .unified {
            chartBars = []
            isChartLoading = false
            chartLastUpdated = nil
            return
        }
        await refreshChart(chartRange, force: forceChart)
    }

    func selectChart(_ range: ChartRange) async {
        guard usage?.planKind != .unified else {
            chartBars = []
            isChartLoading = false
            return
        }
        chartRange = range
        let runtime = runtimes[activeSlot] ?? SlotRuntime()
        chartLastUpdated = runtime.chartUpdatedAt[range]
        if let cached = runtime.chartCache[range] {
            chartBars = cached
            isChartLoading = false
            if isChartStale(range, runtime: runtime) {
                await refreshChart(range, force: true)
            }
            return
        }
        chartBars = []
        isChartLoading = true
        await refreshChart(range, force: false)
    }

    func refreshLast() async {
        guard let runtime = runtimes[activeSlot], let auth = runtime.auth, canFetchEvents(auth, userId: runtime.userId) else {
            return
        }
        do {
            lastEvents = try await api.lastEvents(auth: auth, userId: runtime.userId, pageSize: 20)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshChart(_ range: ChartRange, force: Bool) async {
        var runtime = runtimes[activeSlot] ?? SlotRuntime()
        if !force, let cached = runtime.chartCache[range], !isChartStale(range, runtime: runtime) {
            chartBars = cached
            chartLastUpdated = runtime.chartUpdatedAt[range]
            isChartLoading = false
            return
        }
        guard let auth = runtime.auth, canFetchEvents(auth, userId: runtime.userId) else { return }
        isChartLoading = true
        let (start, end) = ChartAggregator.window(for: range)
        do {
            let events = try await api.allEvents(auth: auth, userId: runtime.userId, start: start, end: end)
            runtime.eventCache[range] = events
            let bars = ChartAggregator.bars(events: events, range: range)
            runtime.chartCache[range] = bars
            let now = Date()
            runtime.chartUpdatedAt[range] = now
            runtimes[activeSlot] = runtime
            if chartRange == range {
                chartBars = bars
                chartLastUpdated = now
            }
        } catch {
            errorMessage = error.localizedDescription
            runtimes[activeSlot] = runtime
        }
        if chartRange == range {
            isChartLoading = false
        }
    }

    private func isChartStale(_ range: ChartRange, runtime: SlotRuntime) -> Bool {
        guard let updated = runtime.chartUpdatedAt[range] else { return true }
        return Date().timeIntervalSince(updated) >= chartStaleInterval(for: range)
    }

    private func canFetchEvents(_ auth: CursorAuth, userId: Int) -> Bool {
        switch auth {
        case .bearer: return true
        case .cookie: return userId > 0
        }
    }

    @discardableResult
    private func unwrapPersistedTokenIfNeeded(slot: CursorAccountSlot) -> Bool {
        guard let stored = TokenStore.load(slot: slot), !stored.isEmpty else { return false }
        switch CursorLocalToken.unwrapStored(stored) {
        case .success(let plain):
            if plain != stored { TokenStore.save(plain, slot: slot) }
            setHasToken(true, slot: slot)
            return true
        case .failure:
            return false
        }
    }

    private func clearRuntime(slot: CursorAccountSlot) {
        runtimes[slot] = SlotRuntime()
        if slot == activeSlot {
            chartBars = []
            lastEvents = []
            chartLastUpdated = nil
            grokBot = nil
        }
    }

    private func publishActiveSlot() {
        UserDefaults.standard.set(activeSlot.rawValue, forKey: Self.activeSlotKey)
        usage = usage(for: activeSlot)
        hasToken = hasToken(for: activeSlot)
        errorMessage = error(for: activeSlot)
        lastUpdated = activeSlot == .primary ? primaryUpdated : secondaryUpdated
        isLoading = activeSlot == .primary ? primaryLoading : secondaryLoading
        let runtime = runtimes[activeSlot] ?? SlotRuntime()
        grokBot = runtime.grokBot
        chartBars = runtime.chartCache[chartRange] ?? []
        chartLastUpdated = runtime.chartUpdatedAt[chartRange]
        lastEvents = []
        Task { await refreshDetails() }
    }

    // MARK: - Slot field helpers

    private func setUsage(_ value: PeriodUsage?, slot: CursorAccountSlot) {
        if slot == .primary { primaryUsage = value } else { secondaryUsage = value }
    }

    private func setGrok(_ value: GrokBotUsage?, slot: CursorAccountSlot) {
        var runtime = runtimes[slot] ?? SlotRuntime()
        runtime.grokBot = value
        runtimes[slot] = runtime
        if slot == activeSlot { grokBot = value }
    }

    private func setEmail(_ value: String?, slot: CursorAccountSlot) {
        if slot == .primary { primaryEmail = value } else { secondaryEmail = value }
    }

    private func setHasToken(_ value: Bool, slot: CursorAccountSlot) {
        if slot == .primary { primaryHasToken = value } else { secondaryHasToken = value }
    }

    private func setError(_ value: String?, slot: CursorAccountSlot) {
        if slot == .primary { primaryError = value } else { secondaryError = value }
    }

    private func setUpdated(_ value: Date?, slot: CursorAccountSlot) {
        if slot == .primary { primaryUpdated = value } else { secondaryUpdated = value }
    }

    private func setLoading(_ value: Bool, slot: CursorAccountSlot) {
        if slot == .primary { primaryLoading = value } else { secondaryLoading = value }
        if slot == activeSlot { isLoading = value }
    }
}

private struct SlotRuntime {
    var userId: Int = 0
    var auth: CursorAuth?
    var grokBot: GrokBotUsage?
    var chartCache: [ChartRange: [ChartBar]] = [:]
    var eventCache: [ChartRange: [UsageEvent]] = [:]
    var chartUpdatedAt: [ChartRange: Date] = [:]
}
