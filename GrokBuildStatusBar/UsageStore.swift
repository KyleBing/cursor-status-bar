import Foundation
import Combine

@MainActor
final class UsageStore: ObservableObject {
    // 当前面板选中的账号（摘要 / token 编辑）
    @Published var activeSlot: GrokBuildAccountSlot = .primary {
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
    @Published var errorMessage: String?
    @Published var isLoading = false
    @Published var hasToken = false
    @Published var lastUpdated: Date?

    // 菜单栏外圈 API / Ond 柱，默认关闭；双账号时菜单栏仍画两个扇形
    @Published var showExtraRings: Bool = false {
        didSet { UserDefaults.standard.set(showExtraRings, forKey: Self.extraRingsKey) }
    }

    private static let extraRingsKey = "showExtraStatusRings"
    private static let activeSlotKey = "activeGrokBuildAccountSlot"

    private let api = GrokBuildAPI()
    private var runtimes: [GrokBuildAccountSlot: SlotRuntime] = [
        .primary: SlotRuntime(),
        .secondary: SlotRuntime()
    ]
    private var timer: Timer?

    // 是否配置了第二个账号
    var hasSecondaryAccount: Bool { secondaryHasToken }

    // 菜单栏要不要画双扇形
    var showsDualPies: Bool { primaryHasToken && secondaryHasToken }

    func usage(for slot: GrokBuildAccountSlot) -> PeriodUsage? {
        slot == .primary ? primaryUsage : secondaryUsage
    }

    func email(for slot: GrokBuildAccountSlot) -> String? {
        slot == .primary ? primaryEmail : secondaryEmail
    }

    func hasToken(for slot: GrokBuildAccountSlot) -> Bool {
        slot == .primary ? primaryHasToken : secondaryHasToken
    }

    func error(for slot: GrokBuildAccountSlot) -> String? {
        slot == .primary ? primaryError : secondaryError
    }

    func configDir(for slot: GrokBuildAccountSlot) -> String {
        TokenStore.loadConfigDir(slot: slot)
            ?? (slot == .primary ? GrokBuildLocalToken.defaultConfigRoot.path : "")
    }

    init() {
        showExtraRings = UserDefaults.standard.bool(forKey: Self.extraRingsKey)
        if let raw = UserDefaults.standard.string(forKey: Self.activeSlotKey),
           let slot = GrokBuildAccountSlot(rawValue: raw) {
            activeSlot = slot
        }
        primaryEmail = TokenStore.loadEmail(slot: .primary)
        secondaryEmail = TokenStore.loadEmail(slot: .secondary)
        primaryHasToken = TokenStore.load(slot: .primary)?.isEmpty == false
        secondaryHasToken = TokenStore.load(slot: .secondary)?.isEmpty == false
        hasToken = hasToken(for: activeSlot)

        importFromGrokBuildIfNeeded(slot: .primary)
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

    func importFromGrokBuildIfNeeded(slot: GrokBuildAccountSlot = .primary) {
        if TokenStore.load(slot: slot)?.isEmpty == false {
            _ = unwrapPersistedTokenIfNeeded(slot: slot)
            return
        }
        let path = TokenStore.loadConfigDir(slot: slot)
        let result: Result<GrokBuildLocalToken.LocalProfile, GrokBuildLocalToken.ImportError>
        if let path, !path.isEmpty {
            result = GrokBuildLocalToken.readLocalProfile(configPath: path)
        } else if slot == .primary {
            result = GrokBuildLocalToken.readLocalProfile()
        } else {
            return
        }
        if case .success(let profile) = result {
            persistProfile(profile, slot: slot)
        }
    }

    @discardableResult
    func importTokenFromGrokBuild(slot: GrokBuildAccountSlot? = nil) -> String? {
        let target = slot ?? activeSlot
        let path = TokenStore.loadConfigDir(slot: target)
        return importToken(slot: target, configPath: path)
    }

    @discardableResult
    func importToken(slot: GrokBuildAccountSlot, configPath: String?) -> String? {
        let result: Result<GrokBuildLocalToken.LocalProfile, GrokBuildLocalToken.ImportError>
        if let configPath, !configPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result = GrokBuildLocalToken.readLocalProfile(configPath: configPath)
        } else if slot == .primary {
            result = GrokBuildLocalToken.readLocalProfile()
        } else {
            errorMessage = GrokBuildLocalToken.ImportError.dbMissing.localizedDescription
            setError(GrokBuildLocalToken.ImportError.dbMissing.localizedDescription, slot: slot)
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

    func applyConfigDir(_ path: String, slot: GrokBuildAccountSlot) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            TokenStore.deleteConfigDir(slot: slot)
        } else {
            TokenStore.saveConfigDir(trimmed, slot: slot)
        }
    }

    func applyToken(_ raw: String, slot: GrokBuildAccountSlot? = nil) {
        let target = slot ?? activeSlot
        let usable: String
        switch GrokBuildLocalToken.unwrapStored(raw) {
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

    func clearAccount(_ slot: GrokBuildAccountSlot) {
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

    private func persistProfile(_ profile: GrokBuildLocalToken.LocalProfile, slot: GrokBuildAccountSlot) {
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
            for slot in GrokBuildAccountSlot.allCases {
                group.addTask { @MainActor in
                    await self.refreshPeriod(slot: slot, forceAuth: forceAuth)
                }
            }
        }
        publishActiveSlot()
    }

    func refreshPeriod(slot: GrokBuildAccountSlot, forceAuth: Bool = false) async {
        guard let stored = TokenStore.load(slot: slot), !stored.isEmpty else {
            setHasToken(false, slot: slot)
            setUsage(nil, slot: slot)
            setGrok(nil, slot: slot)
            if slot == activeSlot {
                hasToken = false
                usage = nil
                grokBot = nil
                errorMessage = GrokBuildAPIError.missingToken.localizedDescription
            }
            // 副号没 token 不算错误
            if slot == .primary {
                setError(GrokBuildAPIError.missingToken.localizedDescription, slot: slot)
            } else {
                setError(nil, slot: slot)
            }
            return
        }

        let token: String
        switch GrokBuildLocalToken.unwrapStored(stored) {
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
        guard let resolved = GrokBuildCookie.resolve(token) else {
            setError(GrokBuildAPIError.badCookie.localizedDescription, slot: slot)
            if slot == activeSlot {
                errorMessage = GrokBuildAPIError.badCookie.localizedDescription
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

    // forceChart 保留兼容旧调用；面板已不再展示柱状图 / 最近用量
    func refreshDetails(forceChart: Bool = false) async {
        _ = forceChart
        await refreshPeriod(slot: activeSlot)
    }

    @discardableResult
    private func unwrapPersistedTokenIfNeeded(slot: GrokBuildAccountSlot) -> Bool {
        guard let stored = TokenStore.load(slot: slot), !stored.isEmpty else { return false }
        switch GrokBuildLocalToken.unwrapStored(stored) {
        case .success(let plain):
            if plain != stored { TokenStore.save(plain, slot: slot) }
            setHasToken(true, slot: slot)
            return true
        case .failure:
            return false
        }
    }

    private func clearRuntime(slot: GrokBuildAccountSlot) {
        runtimes[slot] = SlotRuntime()
        if slot == activeSlot {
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
        Task { await refreshDetails() }
    }

    // MARK: - Slot field helpers

    private func setUsage(_ value: PeriodUsage?, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryUsage = value } else { secondaryUsage = value }
    }

    private func setGrok(_ value: GrokBotUsage?, slot: GrokBuildAccountSlot) {
        var runtime = runtimes[slot] ?? SlotRuntime()
        runtime.grokBot = value
        runtimes[slot] = runtime
        if slot == activeSlot { grokBot = value }
    }

    private func setEmail(_ value: String?, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryEmail = value } else { secondaryEmail = value }
    }

    private func setHasToken(_ value: Bool, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryHasToken = value } else { secondaryHasToken = value }
    }

    private func setError(_ value: String?, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryError = value } else { secondaryError = value }
    }

    private func setUpdated(_ value: Date?, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryUpdated = value } else { secondaryUpdated = value }
    }

    private func setLoading(_ value: Bool, slot: GrokBuildAccountSlot) {
        if slot == .primary { primaryLoading = value } else { secondaryLoading = value }
        if slot == activeSlot { isLoading = value }
    }
}

private struct SlotRuntime {
    var userId: Int = 0
    var auth: GrokBuildAuth?
    var grokBot: GrokBotUsage?
}
