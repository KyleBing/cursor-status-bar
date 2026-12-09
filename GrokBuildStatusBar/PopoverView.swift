import SwiftUI
import AppKit
import Charts
import ServiceManagement

// 面板顶部的一级 tab
enum PopoverTab: String, CaseIterable, Identifiable {
    case grokBuild
    case deepSeek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .grokBuild: return "Grok Build"
        case .deepSeek: return "DeepSeek"
        }
    }
}

struct PopoverView: View {
    @EnvironmentObject var store: UsageStore
    // 面板最大高度；没有图表和最近用量时按内容收起，不再占满这块高度
    var maxPanelHeight: CGFloat = 700
    var onContentHeight: (CGFloat) -> Void = { _ in }
    // 记住上次停留的 tab，下次打开面板保持选择
    @AppStorage("selectedPopoverTab") private var selectedTab: PopoverTab = .grokBuild
    // 账号设置默认折叠，展开状态记住
    @AppStorage("grokAccountsExpanded") private var accountsExpanded = false
    @State private var tokenDraft = ""
    @State private var configDirDraft = ""
    @State private var showToken = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var tokenCopiedHint = false
    // 设置区正在编辑的账号（可与面板选中账号同步）
    @State private var settingsSlot: GrokBuildAccountSlot = .primary
    @State private var discovered: [GrokBuildLocalToken.DiscoveredInstall] = []
    @State private var isScanning = false
    // 界面语言：改动后要重启才生效，所以单独记一个待重启标记
    @State private var language = AppLanguage.current
    @State private var languageNeedsRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            tabPicker
            switch selectedTab {
            case .grokBuild:
                grokBuildTab
            case .deepSeek:
                DeepSeekView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(maxWidth: .infinity, maxHeight: fillPanel ? .infinity : nil, alignment: .top)
        .frame(width: 360, height: fillPanel ? maxPanelHeight : nil, alignment: .top)
        .fixedSize(horizontal: false, vertical: !fillPanel)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { reportHeight(geo.size.height) }
                    .onChange(of: geo.size.height) { _, height in
                        reportHeight(height)
                    }
            }
        )
        .task {
            // 旧版 tab 原始值是 cursor，迁到 grokBuild
            if UserDefaults.standard.string(forKey: "selectedPopoverTab") == "cursor" {
                selectedTab = .grokBuild
            }
            settingsSlot = store.activeSlot
            loadDrafts(for: settingsSlot)
            await store.refreshDetails()
        }
        .onChange(of: store.activeSlot) { _, slot in
            settingsSlot = slot
            loadDrafts(for: slot)
        }
    }

    private func loadDrafts(for slot: GrokBuildAccountSlot) {
        tokenDraft = TokenStore.load(slot: slot) ?? ""
        configDirDraft = store.configDir(for: slot)
    }

    private var tabPicker: some View {
        Picker("tab", selection: $selectedTab) {
            ForEach(PopoverTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    // DeepSeek 有图/列表时铺满；Grok Build 只按内容高度
    private var fillPanel: Bool {
        selectedTab == .deepSeek
    }

    private func reportHeight(_ height: CGFloat) {
        let next = fillPanel ? maxPanelHeight : height
        DispatchQueue.main.async {
            onContentHeight(next)
        }
    }

    // Grok Build 面板：进度条与设置，不再展示柱状图 / 最近用量
    private var grokBuildTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            summary
            if store.hasSecondaryAccount {
                accountPicker
            }
            settings
        }
        .frame(maxWidth: .infinity, maxHeight: fillPanel ? .infinity : nil, alignment: .topLeading)
    }

    private var accountPicker: some View {
        Picker("account", selection: $store.activeSlot) {
            ForEach(GrokBuildAccountSlot.allCases) { slot in
                Text(accountPickerTitle(slot)).tag(slot)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func accountPickerTitle(_ slot: GrokBuildAccountSlot) -> String {
        if let email = store.email(for: slot), !email.isEmpty {
            let short = email.split(separator: "@").first.map(String.init) ?? email
            return short
        }
        return slot.title
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Grok Build usage")
                    .font(.headline)
                // 标题旁显示最近一次用量刷新的相对时间
                if store.lastUpdated != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(relativeUpdated(from: store.lastUpdated, now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if store.isLoading {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                // 版本号来自 Info.plist，与 GitHub tag 对齐
                Text("v\(appVersion)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                githubLink
                // 与 DeepSeek 标题栏一致：右侧圆形刷新图标
                Button {
                    Task { await store.refreshDetails() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Refresh usage")
            }

            if store.hasSecondaryAccount {
                dualAccountOverview
            }

            if let usage = store.usage {
                // 旧套餐：Auto + API；融合套餐：一条 Included
                if usage.planKind == .unified {
                    labeledPct("Included", usage.autoRemaining)
                } else {
                    labeledPct("Auto", usage.autoRemaining)
                    labeledPct("API", usage.apiRemaining)
                }
                // On-demand 用金额代替百分比，有上限时仍保留进度条
                if let ond = usage.ondLabel {
                    HStack(spacing: 8) {
                        Text("Ond")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 36, alignment: .leading)
                        Text(ond)
                            .font(.subheadline.monospacedDigit())
                            .fixedSize()
                        if let ondPct = usage.ondRemaining {
                            ProgressView(value: Double(ondPct), total: 100)
                                .tint(ondPct <= 15 ? .red : .green)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                // Grok Bot 周用量：GetSandUsageStatus 有额度时才显示
                if let grok = store.grokBot {
                    labeledPct("Grok", grok.remaining)
                }
                // 左侧重置日期，右侧剩余时长靠右、深色
                if let when = usage.resetWhenLabel, let left = usage.remainingDurationLabel {
                    resetDurationRow(when: when, remaining: left)
                }
                if let grok = store.grokBot,
                   let when = grok.resetWhenLabel,
                   let left = grok.remainingDurationLabel {
                    resetDurationRow(when: when, remaining: left)
                }
            } else if let err = store.errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            } else {
                Text("Refresh after saving token").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // 双账号总览：绿 / 青对应菜单栏两个扇形
    private var dualAccountOverview: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(GrokBuildAccountSlot.allCases) { slot in
                let selected = store.activeSlot == slot
                HStack(spacing: 8) {
                    Circle()
                        .fill(slot == .primary ? Color.green : Color.teal)
                        .frame(width: 8, height: 8)
                    Text(store.email(for: slot) ?? slot.title)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let usage = store.usage(for: slot) {
                        Text("\(usage.autoRemaining)%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(usage.autoRemaining <= 15 ? Color.red : Color.primary)
                    } else if store.hasToken(for: slot) {
                        Text("--")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Not set")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { store.activeSlot = slot }
                .opacity(selected ? 1 : 0.72)
            }
        }
        .padding(.vertical, 2)
    }

    // 相对时间随系统 locale 显示
    private func relativeUpdated(from date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    // Bundle 短版本，例如 1.08
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.08"
    }

    private var githubURL: URL {
        URL(string: "https://github.com/KyleBing/cursor-status-bar")!
    }

    private var dashboardURL: URL {
        URL(string: "https://grok.com/dashboard/usage")!
    }

    // 仅显示 GitHub 图标，点击打开仓库；不抢默认键盘焦点，避免打开面板时出现高亮框
    private var githubLink: some View {
        Button {
            NSWorkspace.shared.open(githubURL)
        } label: {
            Image("GitHubMark")
                .resizable()
                .renderingMode(.template)
                .aspectRatio(contentMode: .fit)
                .frame(width: 14, height: 14)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .help("GitHub")
    }

    private func labeledPct(_ title: String, _ pct: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .frame(width: 36, alignment: .leading)
            Text("\(pct)%")
                .font(.subheadline.monospacedDigit())
                .frame(width: 40, alignment: .trailing)
            ProgressView(value: Double(pct), total: 100)
                .tint(pct <= 15 ? .red : .green)
                .frame(maxWidth: .infinity)
        }
    }

    // 重置日期在左，剩余时长 1D 23:34:45 靠右深色
    private func resetDurationRow(when: String, remaining: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(when)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(remaining)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            // 账号设置默认折叠，日常只看用量
            DisclosureGroup(isExpanded: $accountsExpanded) {
                accountsSettingsBody
                    .padding(.top, 6)
            } label: {
                Text("Accounts")
                    .font(.subheadline.weight(.semibold))
            }
        }
    }

    // 折叠区内的账号配置与偏好
    private var accountsSettingsBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("settings account", selection: $settingsSlot) {
                    ForEach(GrokBuildAccountSlot.allCases) { slot in
                        Text(slot.title).tag(slot)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 160)
                .onChange(of: settingsSlot) { _, slot in
                    loadDrafts(for: slot)
                }
                Spacer(minLength: 0)
            }

            Text("Config directory")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("~/Library/Application Support/Cursor", text: $configDirDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                Button("Browse") { browseConfigDir() }
                    .controlSize(.small)
                Button("Scan") { scanInstalls() }
                    .controlSize(.small)
                    .disabled(isScanning)
            }

            if isScanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Scanning…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !discovered.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Found installs")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(discovered.prefix(6)) { install in
                        Button {
                            configDirDraft = install.configRoot.path
                            store.applyConfigDir(install.configRoot.path, slot: settingsSlot)
                            if let token = store.importToken(slot: settingsSlot, configPath: install.configRoot.path) {
                                tokenDraft = token
                                store.activeSlot = settingsSlot
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: install.hasToken ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(install.hasToken ? Color.green : Color.secondary)
                                    .font(.caption2)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(install.email ?? String(localized: "Signed out"))
                                        .font(.caption)
                                        .lineLimit(1)
                                    Text(install.configRoot.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 6) {
                Text("AccessToken")
                    .font(.caption.weight(.semibold))
                Button {
                    copyTokenToPasteboard()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Copy access token")
                if tokenCopiedHint {
                    Text("Access token copied")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack {
                Group {
                    if showToken {
                        TextField("AccessToken or WorkosCursorSessionToken", text: $tokenDraft)
                    } else {
                        SecureField("AccessToken or WorkosCursorSessionToken", text: $tokenDraft)
                    }
                }
                .textFieldStyle(.roundedBorder)
                Button(showToken ? "Hide" : "Show") { showToken.toggle() }
                    .controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button("Import from Grok Build") {
                        store.applyConfigDir(configDirDraft, slot: settingsSlot)
                        if let token = store.importToken(slot: settingsSlot, configPath: configDirDraft) {
                            tokenDraft = token
                            store.activeSlot = settingsSlot
                        }
                    }
                    .help(String(localized: "Import session token from local Grok Build SQLite"))
                    Button("Save") {
                        store.applyConfigDir(configDirDraft, slot: settingsSlot)
                        store.applyToken(tokenDraft, slot: settingsSlot)
                        store.activeSlot = settingsSlot
                    }
                    if settingsSlot == .secondary, store.hasToken(for: .secondary) {
                        Button("Remove") {
                            store.clearAccount(.secondary)
                            loadDrafts(for: .secondary)
                        }
                        .foregroundStyle(.red)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Toggle("Open at login", isOn: Binding(
                        get: { launchAtLogin },
                        set: { on in
                            launchAtLogin = on
                            try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                        }
                    ))
                    .toggleStyle(.checkbox)
                    Spacer(minLength: 0)
                    Button("Quit") {
                        NSApplication.shared.terminate(nil)
                    }
                }
                // 三柱：左绿 Auto、中蓝 API、右橙 Demand；双账号时菜单栏仍显示双扇形
                Toggle("Usage bars", isOn: $store.showExtraRings)
                    .toggleStyle(.checkbox)
                    .help("Three bars: green Auto, blue API, orange On-demand (single account only)")
                // 界面语言：跟随系统 / English / 简体中文，写 AppleLanguages 后重启生效
                HStack(spacing: 6) {
                    Text("Language")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Language", selection: $language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.title).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 110)
                    if languageNeedsRestart {
                        Text("Restart to apply")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button("Relaunch") { AppLanguage.relaunch() }
                            .buttonStyle(.link)
                            .font(.caption2)
                    }
                    Spacer(minLength: 0)
                }
                .onChange(of: language) { _, newValue in
                    // 选择先落盘，重启后读取；提示用户可以立刻重启
                    AppLanguage.current = newValue
                    languageNeedsRestart = true
                }
                // 最后一排：打开 Grok Build Dashboard 网页
                Button {
                    NSWorkspace.shared.open(dashboardURL)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                        Text("Open Grok Build Dashboard")
                    }
                }
                .buttonStyle(.link)
            }
            .controlSize(.small)
        }
    }

    private func browseConfigDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: configDirDraft.isEmpty
            ? GrokBuildLocalToken.defaultConfigRoot.path
            : (configDirDraft as NSString).expandingTildeInPath)
        panel.message = String(localized: "Choose a Grok Build config directory (user-data-dir)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        configDirDraft = url.path
        store.applyConfigDir(url.path, slot: settingsSlot)
    }

    private func scanInstalls() {
        isScanning = true
        discovered = []
        Task.detached(priority: .userInitiated) {
            let found = GrokBuildLocalToken.discoverInstalls()
            await MainActor.run {
                discovered = found
                isScanning = false
            }
        }
    }

    // 复制当前输入框中的 AccessToken，并短暂显示已复制提示
    private func copyTokenToPasteboard() {
        let token = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        tokenCopiedHint = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            tokenCopiedHint = false
        }
    }

}

struct ChartHoverOverlay: View {
    let proxy: ChartProxy
    let bars: [ChartBar]
    let hoverBar: ChartBar?
    let onHover: (ChartBar?) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if let hoverBar, let frame = proxy.plotFrame, let xPos = proxy.position(forX: hoverBar.category) {
                    let plot = geo[frame]
                    Text(hoverBar.tokensLabel)
                        .font(.caption2.monospacedDigit())
                        .fontWeight(.semibold)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .offset(
                            x: min(max(plot.minX + xPos - 18, plot.minX + 4), plot.maxX - 48),
                            y: plot.minY + 4
                        )
                }
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            guard let frame = proxy.plotFrame else { return }
                            let x = point.x - geo[frame].origin.x
                            if let cat: String = proxy.value(atX: x) {
                                onHover(bars.first { $0.category == cat })
                            }
                        case .ended:
                            onHover(nil)
                        }
                    }
            }
        }
    }
}
