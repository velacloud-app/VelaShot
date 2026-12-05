import AppKit
import SwiftUI
import VelaShotCore

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case hotkeys
    case scrolling
    case pin
    case output
    case permissions
    case updates
    case about

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .hotkeys: return "keyboard"
        case .scrolling: return "arrow.up.and.down.text.horizontal"
        case .pin: return "pin"
        case .output: return "square.and.arrow.up"
        case .permissions: return "lock.shield"
        case .updates: return "arrow.down.circle"
        case .about: return "info.circle"
        }
    }

    public func title(languageOverride: String?) -> String {
        switch self {
        case .general: return L10n.tr("settings.tab.general", languageOverride: languageOverride)
        case .hotkeys: return L10n.tr("settings.tab.hotkeys", languageOverride: languageOverride)
        case .scrolling: return L10n.tr("settings.tab.scrolling", languageOverride: languageOverride)
        case .pin: return L10n.tr("settings.tab.pin", languageOverride: languageOverride)
        case .output: return L10n.tr("settings.tab.output", languageOverride: languageOverride)
        case .permissions: return L10n.tr("settings.tab.permissions", languageOverride: languageOverride)
        case .updates: return L10n.tr("settings.tab.updates", languageOverride: languageOverride)
        case .about: return L10n.tr("settings.tab.about", languageOverride: languageOverride)
        }
    }

    /// Apple-style tinted rounded icon badge gradient for sidebar & tab headers.
    fileprivate var badgeGradient: LinearGradient {
        let colors: [Color]
        switch self {
        case .general:
            colors = [Self.rgb(0x7B8798), Self.rgb(0x525D6D)]
        case .hotkeys:
            colors = [Self.rgb(0x818CF8), Self.rgb(0x4F46E5)]
        case .scrolling:
            colors = [Self.rgb(0x38BDF8), Self.rgb(0x0284C7)]
        case .pin:
            colors = [Self.rgb(0xFB923C), Self.rgb(0xEA580C)]
        case .output:
            colors = [Self.rgb(0x34D399), Self.rgb(0x059669)]
        case .permissions:
            colors = [Self.rgb(0x3B9EFF), Self.rgb(0x0066E5)]
        case .updates:
            colors = [Self.rgb(0xA78BFA), Self.rgb(0x7C3AED)]
        case .about:
            colors = [Self.rgb(0x64748B), Self.rgb(0x334155)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    fileprivate var badgeShadowColor: Color {
        switch self {
        case .general: return Self.rgb(0x525D6D, alpha: 0.28)
        case .hotkeys: return Self.rgb(0x4F46E5, alpha: 0.30)
        case .scrolling: return Self.rgb(0x0284C7, alpha: 0.30)
        case .pin: return Self.rgb(0xEA580C, alpha: 0.30)
        case .output: return Self.rgb(0x059669, alpha: 0.28)
        case .permissions: return Self.rgb(0x0066E5, alpha: 0.32)
        case .updates: return Self.rgb(0x7C3AED, alpha: 0.30)
        case .about: return Self.rgb(0x334155, alpha: 0.28)
        }
    }

    private static func rgb(_ hex: UInt32, alpha: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

public struct SettingsWindowView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var permissionManager: PermissionManager
    @EnvironmentObject var pinManager: PinManager
    @EnvironmentObject var updateManager: UpdateManager
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VelaShotOperationGuide.dismissedKey) private var guideDismissed = false
    @StateObject private var guideAnchors = OperationGuideAnchorStore()

    @State private var newGroupName: String = ""
    @State private var renamingGroupId: UUID? = nil
    @State private var renameDraft: String = ""
    @State private var copiedSHA256: String? = nil
    @State private var activeRecordingAction: VelaShotHotkeyAction? = nil
    @State private var recordingKeyMonitor: Any? = nil
    @State private var showingGuide: Bool = false
    @State private var guideStepIndex: Int = 0
    @State private var evaluatedInitialGuide: Bool = false
    @State private var guideScrollResetToken: UUID = UUID()

    public init() {}

    private var launchAtLoginSubtitle: String? {
        if !coordinator.launchAtLoginManager.isBundledApp {
            return L10n.tr("settings.general.launch_dev_binary", languageOverride: lang)
        }
        if coordinator.launchAtLoginManager.requiresApproval {
            return L10n.tr("settings.general.launch_requires_approval", languageOverride: lang)
        }
        return nil
    }

    private var theme: VelaShotTheme {
        VelaShotTheme.resolved(for: coordinator.config.appearanceMode, systemIsDark: systemScheme == .dark)
    }

    private var lang: String? {
        coordinator.config.languageOverride
    }

    private var resolvedLang: String {
        L10n.resolvedLanguageCode(override: lang)
    }

    public var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 196, ideal: 214, max: 248)
        } detail: {
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 18) {
                        tabHeader(for: coordinator.selectedSettingsTab)
                            .id("settings.scroll.top")
                        detailContent(for: coordinator.selectedSettingsTab)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: guideScrollResetToken) { _, _ in
                    scrollProxy.scrollTo("settings.scroll.top", anchor: .top)
                }
            }
            .background(
                LinearGradient(
                    colors: [theme.heroBannerTop, theme.canvas],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.velaShotGuideAnchorStore, guideAnchors)
        .frame(minWidth: 720, minHeight: 500)
        .background(theme.canvas)
        .tint(theme.teal)
        .overlay {
            if showingGuide {
                OperationGuideOverlay(
                    store: guideAnchors,
                    currentIndex: $guideStepIndex,
                    theme: theme,
                    languageOverride: lang,
                    onSelectStep: selectGuideStep,
                    onDismiss: dismissGuide
                )
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showingGuide)
        .onAppear {
            permissionManager.refreshStatus()
            consumePendingGuideRequestIfNeeded()
            evaluateInitialGuideIfNeeded()
        }
        .onDisappear {
            stopHotkeyRecording()
        }
        .onChange(of: coordinator.selectedSettingsTab) { _, _ in
            stopHotkeyRecording()
            if showingGuide {
                guideAnchors.scheduleSettleRefreshes()
            }
        }
        .onChange(of: coordinator.pendingGuideRequest) { _, _ in
            consumePendingGuideRequestIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            stopHotkeyRecording()
        }
    }

    // MARK: - Translucent Frosted Glass Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                velaShotBrandImage("VelaShotMark")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.glassRimGradient, lineWidth: 0.8)
                    )
                    .shadow(color: theme.glassShadow, radius: 5, x: 0, y: 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("app.name", languageOverride: lang))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(theme.inkStrong)
                    Text("v\(coordinator.appVersionString)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.muted)
                }
                Spacer()

                OperationGuideHelpButton(
                    stepID: nil,
                    theme: theme,
                    languageOverride: lang,
                    tooltipKey: "guide.help_full_tooltip"
                )
                .velaShotGuideTarget("sidebar.help")
            }
            .velaShotGuideTarget("sidebar.brand")
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 14)

            glassDivider
                .padding(.horizontal, 12)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(SettingsTab.allCases) { tab in
                        SidebarTabRow(
                            tab: tab,
                            title: tab.title(languageOverride: lang),
                            isSelected: coordinator.selectedSettingsTab == tab,
                            statusDotColor: sidebarDotColor(for: tab),
                            statusDotAccessibilityLabel: sidebarDotLabel(for: tab),
                            theme: theme
                        ) {
                            coordinator.selectedSettingsTab = tab
                        }
                    }
                }
                .velaShotGuideTarget("sidebar.nav")
                .padding(10)
            }
        }
        .background(theme.sidebarSurface.opacity(theme.isDark ? 0.56 : 0.62))
        .background(.ultraThinMaterial)
    }

    private func sidebarDotColor(for tab: SettingsTab) -> Color? {
        if tab == .permissions && !permissionManager.hasScreenRecording {
            return theme.warning
        } else if tab == .updates && updateManager.state.hasActionableUpdate {
            return theme.teal
        } else if tab == .hotkeys && !coordinator.conflictedHotkeys.isEmpty {
            return theme.warning
        }
        return nil
    }

    private func sidebarDotLabel(for tab: SettingsTab) -> String? {
        if tab == .permissions && !permissionManager.hasScreenRecording {
            return L10n.tr("permission.status.not_granted", languageOverride: lang)
        } else if tab == .updates && updateManager.state.hasActionableUpdate {
            return L10n.tr("update.status.ready", languageOverride: lang)
        } else if tab == .hotkeys && !coordinator.conflictedHotkeys.isEmpty {
            return L10n.tr("settings.hotkeys.conflict_warning", languageOverride: lang)
        }
        return nil
    }

    private func tabHeader(for tab: SettingsTab) -> some View {
        HStack(spacing: 12) {
            SettingsTabIconBadge(tab: tab, size: 34, isOnActiveSelection: false)
                .accessibilityHidden(true)

            Text(tab.title(languageOverride: lang))
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(theme.inkStrong)

            OperationGuideHelpButton(
                stepID: VelaShotOperationGuide.preferredStepID(forPage: tab.rawValue),
                theme: theme,
                languageOverride: lang,
                tooltipKey: "guide.help_page_tooltip"
            )

            Spacer()
        }
        .velaShotGuideTarget("tab.header")
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func detailContent(for tab: SettingsTab) -> some View {
        switch tab {
        case .general: generalTab
        case .hotkeys: hotkeysTab
        case .scrolling: scrollingTab
        case .pin: pinTab
        case .output: outputTab
        case .permissions: permissionsTab
        case .updates: updatesTab
        case .about: aboutTab
        }
    }

    // MARK: - 1. General Tab

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.general.section_app", languageOverride: lang),
                guideTargetID: "general.app"
            ) {
                VStack(spacing: 13) {
                    toggleRow(
                        title: L10n.tr("settings.general.launch_at_login", languageOverride: lang),
                        subtitle: launchAtLoginSubtitle,
                        isOn: Binding(
                            get: { coordinator.config.launchAtLogin },
                            set: { coordinator.setLaunchAtLogin($0) }
                        )
                    )

                    glassDivider

                    HStack {
                        Text(L10n.tr("settings.general.appearance", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { coordinator.config.appearanceMode },
                            set: { mode in coordinator.updateConfig { $0.appearanceMode = mode } }
                        )) {
                            Text(L10n.tr("settings.general.appearance.system", languageOverride: lang))
                                .tag(AppAppearanceMode.system)
                            Text(L10n.tr("settings.general.appearance.light", languageOverride: lang))
                                .tag(AppAppearanceMode.light)
                            Text(L10n.tr("settings.general.appearance.dark", languageOverride: lang))
                                .tag(AppAppearanceMode.dark)
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.general.appearance", languageOverride: lang))
                        .pickerStyle(.segmented)
                        .frame(width: 224)
                    }

                    glassDivider

                    HStack {
                        Text(L10n.tr("settings.general.language", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding<String>(
                            get: { coordinator.config.languageOverride ?? "system" },
                            set: { selected in
                                coordinator.updateConfig {
                                    $0.languageOverride = (selected == "system") ? nil : selected
                                }
                            }
                        )) {
                            Text(L10n.tr("settings.general.language.system", languageOverride: lang)).tag("system")
                            Text("简体中文").tag("zh-Hans")
                            Text("English").tag("en")
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.general.language", languageOverride: lang))
                        .pickerStyle(.segmented)
                        .frame(width: 244)
                    }
                }
            }

            settingsCard(
                title: L10n.tr("settings.general.section_capture", languageOverride: lang),
                guideTargetID: "general.capture"
            ) {
                VStack(spacing: 13) {
                    HStack {
                        Text(L10n.tr("settings.general.window_capture_style", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { coordinator.config.windowCaptureStyle },
                            set: { style in coordinator.updateConfig { $0.windowCaptureStyle = style } }
                        )) {
                            Text(L10n.tr("settings.general.window_capture_style.independent", languageOverride: lang))
                                .tag(WindowCaptureStyle.independentRoundedNoShadow)
                            Text(L10n.tr("settings.general.window_capture_style.flat_crop", languageOverride: lang))
                                .tag(WindowCaptureStyle.flatCrop)
                            Text(L10n.tr("settings.general.window_capture_style.with_shadow", languageOverride: lang))
                                .tag(WindowCaptureStyle.roundedWithShadow)
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.general.window_capture_style", languageOverride: lang))
                        .frame(width: 244)
                    }

                    glassDivider

                    toggleRow(
                        title: L10n.tr("settings.general.include_cursor", languageOverride: lang),
                        isOn: Binding(
                            get: { coordinator.config.includeCursorInCapture },
                            set: { val in coordinator.updateConfig { $0.includeCursorInCapture = val } }
                        )
                    )

                    glassDivider

                    HStack {
                        Text(L10n.tr("settings.general.delay_seconds", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Stepper(
                            value: Binding(
                                get: { coordinator.config.delaySeconds },
                                set: { val in coordinator.updateConfig { $0.delaySeconds = val } }
                            ),
                            in: 0...15
                        ) {
                            Text("\(coordinator.config.delaySeconds) s")
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.inkStrong)
                                .frame(minWidth: 38, alignment: .trailing)
                        }
                        .accessibilityLabel(L10n.tr("settings.general.delay_seconds", languageOverride: lang))
                    }

                    glassDivider

                    HStack {
                        Text(L10n.tr("settings.general.default_color_format", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { coordinator.config.defaultColorFormat },
                            set: { fmt in coordinator.updateConfig { $0.defaultColorFormat = fmt } }
                        )) {
                            Text(L10n.tr("overlay.color.format.hex", languageOverride: lang)).tag(ColorFormat.hex)
                            Text(L10n.tr("overlay.color.format.rgb", languageOverride: lang)).tag(ColorFormat.rgb)
                            Text(L10n.tr("overlay.color.format.hsl", languageOverride: lang)).tag(ColorFormat.hsl)
                            Text("SwiftUI").tag(ColorFormat.swiftUI)
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.general.default_color_format", languageOverride: lang))
                        .pickerStyle(.segmented)
                        .frame(width: 244)
                    }

                    glassDivider

                    HStack {
                        Text(L10n.tr("settings.general.history_limit", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Stepper(
                            value: Binding(
                                get: { coordinator.config.historyLimit },
                                set: { val in coordinator.updateConfig { $0.historyLimit = val } }
                            ),
                            in: 1...30
                        ) {
                            Text("\(coordinator.config.historyLimit)")
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.inkStrong)
                                .frame(minWidth: 28, alignment: .trailing)
                        }
                        .accessibilityLabel(L10n.tr("settings.general.history_limit", languageOverride: lang))
                    }
                }
            }
        }
    }

    // MARK: - 2. Hotkeys Tab

    private var hotkeysTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.hotkeys.section_preset", languageOverride: lang),
                guideTargetID: "hotkeys.presets"
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    Text(L10n.tr("settings.hotkeys.preset", languageOverride: lang))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.muted)

                    HStack(alignment: .top, spacing: 12) {
                        presetCardButton(
                            title: L10n.tr("settings.hotkeys.preset.option_family", languageOverride: lang),
                            summaryTokens: ["⌥A", "⌥S", "⌥L", "⌥O", "⇧⌥X"],
                            footnote: nil,
                            isSelected: isOptionFamilyPresetActive
                        ) {
                            stopHotkeyRecording()
                            coordinator.applyHotkeyPreset(.optionFamily)
                        }

                        presetCardButton(
                            title: L10n.tr("settings.hotkeys.preset.snipaste_classic", languageOverride: lang),
                            summaryTokens: ["F1", "F3", "⇧F1", "⌥F1", "⇧F4"],
                            footnote: L10n.tr("settings.hotkeys.fn_note", languageOverride: lang),
                            isSelected: isSnipastePresetActive
                        ) {
                            stopHotkeyRecording()
                            coordinator.applyHotkeyPreset(.snipasteClassic)
                        }
                    }
                }
            }

            settingsCard(
                title: L10n.tr("settings.hotkeys.section_bindings", languageOverride: lang),
                guideTargetID: "hotkeys.bindings"
            ) {
                VStack(spacing: 12) {
                    hotkeyBindingRow(
                        action: .areaCapture,
                        title: L10n.tr("settings.hotkeys.area_capture", languageOverride: lang),
                        hotkey: coordinator.config.areaCaptureHotkey
                    ) { newKey in
                        coordinator.updateConfig { $0.areaCaptureHotkey = newKey }
                    }

                    glassDivider

                    hotkeyBindingRow(
                        action: .pin,
                        title: L10n.tr("settings.hotkeys.pin", languageOverride: lang),
                        hotkey: coordinator.config.pinHotkey
                    ) { newKey in
                        coordinator.updateConfig { $0.pinHotkey = newKey }
                    }

                    glassDivider

                    hotkeyBindingRow(
                        action: .scrollCapture,
                        title: L10n.tr("settings.hotkeys.scroll_capture", languageOverride: lang),
                        hotkey: coordinator.config.scrollCaptureHotkey
                    ) { newKey in
                        coordinator.updateConfig { $0.scrollCaptureHotkey = newKey }
                    }

                    glassDivider

                    hotkeyBindingRow(
                        action: .ocr,
                        title: L10n.tr("settings.hotkeys.ocr", languageOverride: lang),
                        hotkey: coordinator.config.ocrHotkey
                    ) { newKey in
                        coordinator.updateConfig { $0.ocrHotkey = newKey }
                    }

                    glassDivider

                    hotkeyBindingRow(
                        action: .toggleMouseThrough,
                        title: L10n.tr("settings.hotkeys.toggle_mouse_through", languageOverride: lang),
                        hotkey: coordinator.config.toggleMouseThroughHotkey
                    ) { newKey in
                        coordinator.updateConfig { $0.toggleMouseThroughHotkey = newKey }
                    }
                }
            }
        }
    }

    private var isOptionFamilyPresetActive: Bool {
        let c = coordinator.config
        return c.areaCaptureHotkey == .defaultAreaCapture
            && c.pinHotkey == .defaultPin
            && c.scrollCaptureHotkey == .defaultScrollCapture
            && c.ocrHotkey == .defaultOCR
            && c.toggleMouseThroughHotkey == .defaultToggleMouseThrough
    }

    private var isSnipastePresetActive: Bool {
        let c = coordinator.config
        return c.areaCaptureHotkey == .snipasteAreaCapture
            && c.pinHotkey == .snipastePin
            && c.scrollCaptureHotkey == .snipasteScrollCapture
            && c.ocrHotkey == .snipasteOCR
            && c.toggleMouseThroughHotkey == .snipasteToggleMouseThrough
    }

    private func presetCardButton(
        title: String,
        summaryTokens: [String],
        footnote: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(isSelected ? theme.teal : theme.subtle)
                        .padding(.top, 1)
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.inkStrong)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                FlowWrapLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                    ForEach(summaryTokens, id: \.self) { token in
                        Text(token)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(isSelected ? theme.teal : theme.muted)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(
                                isSelected ? theme.surface.opacity(theme.isDark ? 0.85 : 0.96) : theme.surface.opacity(0.65),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? theme.teal.opacity(0.32) : theme.panelBorder,
                                        lineWidth: 0.7
                                    )
                            )
                    }
                }

                if let footnote, !footnote.isEmpty {
                    Text(footnote)
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? theme.selectedRow : theme.surfaceSubtle.opacity(theme.isDark ? 0.65 : 0.80),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? theme.teal : theme.line, lineWidth: isSelected ? 1.25 : 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func hotkeyBindingRow(
        action: VelaShotHotkeyAction,
        title: String,
        hotkey: HotkeyConfig,
        onRecorded: @escaping (HotkeyConfig) -> Void
    ) -> some View {
        let hasConflict = coordinator.conflictedHotkeys.contains(action)
        let isRecording = (activeRecordingAction == action)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.inkStrong)
                if hasConflict {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.warning)
                        Text(L10n.tr("settings.hotkeys.conflict_warning", languageOverride: lang))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.warning)
                            .textSelection(.enabled)
                    }
                }
            }
            Spacer()
            HotkeyRecorderButton(
                title: title,
                hotkey: hotkey,
                isRecording: isRecording,
                languageOverride: lang,
                theme: theme
            ) {
                if isRecording {
                    stopHotkeyRecording()
                } else {
                    startHotkeyRecording(for: action, onRecorded: onRecorded)
                }
            }
        }
    }

    private func startHotkeyRecording(
        for action: VelaShotHotkeyAction,
        onRecorded: @escaping (HotkeyConfig) -> Void
    ) {
        let wasAlreadyRecording = (activeRecordingAction != nil)
        if let existingMonitor = recordingKeyMonitor {
            NSEvent.removeMonitor(existingMonitor)
            recordingKeyMonitor = nil
        }
        if !wasAlreadyRecording {
            coordinator.hotkeyManager.unregisterAll()
        }
        activeRecordingAction = action

        recordingKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let keyCode = UInt32(event.keyCode)

            // Escape without primary/shift modifiers cancels recording cleanly even when Caps Lock is on.
            if event.keyCode == 53 && mods.isEmpty {
                stopHotkeyRecording()
                return nil
            }

            // Allow bare or modified function keys (F1-F19) for Snipaste-style shortcuts.
            // For non-function keys, reject bare keys AND bare Shift+key (require ⌘, ⌥, or ⌃).
            let isFnKey = CarbonHotkeyManager.isFunctionKey(keyCode)
            let hasPrimaryModifier = !mods.intersection([.command, .option, .control]).isEmpty
            guard isFnKey || hasPrimaryModifier else {
                NSSound.beep()
                return nil
            }

            let formatted = CarbonHotkeyManager.formatHotkey(keyCode: keyCode, cocoaModifiers: mods)
            stopHotkeyRecording(restoreHotkeys: false)
            onRecorded(formatted)
            coordinator.reregisterHotkeys()
            return nil
        }
    }

    private func stopHotkeyRecording(restoreHotkeys: Bool = true) {
        let wasRecording = (activeRecordingAction != nil || recordingKeyMonitor != nil)
        activeRecordingAction = nil
        if let monitor = recordingKeyMonitor {
            NSEvent.removeMonitor(monitor)
            recordingKeyMonitor = nil
        }
        if wasRecording && restoreHotkeys {
            coordinator.reregisterHotkeys()
        }
    }

    // MARK: - 3. Scrolling Tab

    private var scrollingTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.scrolling.section_guardrails", languageOverride: lang),
                guideTargetID: "scrolling.guardrails"
            ) {
                VStack(spacing: 13) {
                    stepperRow(
                        title: L10n.tr("settings.scrolling.max_height", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.maxHeightPixels) px",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.maxHeightPixels },
                            set: { val in
                                coordinator.updateConfig {
                                    $0.scrollConfig.maxHeightPixels = max(2_000, min(60_000, val))
                                }
                            }
                        ),
                        range: 2_000...60_000,
                        step: 2_000
                    )

                    glassDivider

                    stepperRow(
                        title: L10n.tr("settings.scrolling.max_frames", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.maxFrames)",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.maxFrames },
                            set: { val in
                                coordinator.updateConfig {
                                    $0.scrollConfig.maxFrames = max(10, min(1_000, val))
                                }
                            }
                        ),
                        range: 10...1_000,
                        step: 20
                    )

                    glassDivider

                    stepperRow(
                        title: L10n.tr("settings.scrolling.max_memory", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.maxMemoryBytes / (1024 * 1024)) MB",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.maxMemoryBytes / (1024 * 1024) },
                            set: { mb in
                                coordinator.updateConfig {
                                    $0.scrollConfig.maxMemoryBytes = max(32, min(600, mb)) * 1024 * 1024
                                }
                            }
                        ),
                        range: 32...600,
                        step: 32
                    )
                }
            }

            settingsCard(
                title: L10n.tr("settings.scrolling.section_autoscroll", languageOverride: lang),
                guideTargetID: "scrolling.autoscroll"
            ) {
                VStack(spacing: 13) {
                    stepperRow(
                        title: L10n.tr("settings.scrolling.auto_step", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.autoScrollStepPixels) px",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.autoScrollStepPixels },
                            set: { val in
                                coordinator.updateConfig {
                                    $0.scrollConfig.autoScrollStepPixels = max(40, min(600, val))
                                }
                            }
                        ),
                        range: 40...600,
                        step: 20
                    )

                    glassDivider

                    stepperRow(
                        title: L10n.tr("settings.scrolling.auto_interval", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.autoScrollIntervalMs) ms",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.autoScrollIntervalMs },
                            set: { val in
                                coordinator.updateConfig {
                                    $0.scrollConfig.autoScrollIntervalMs = max(60, min(500, val))
                                }
                            }
                        ),
                        range: 60...500,
                        step: 20
                    )

                    glassDivider

                    stepperRow(
                        title: L10n.tr("settings.scrolling.bottom_frames", languageOverride: lang),
                        valueText: "\(coordinator.config.scrollConfig.bottomOutConsecutiveFrames)",
                        value: Binding(
                            get: { coordinator.config.scrollConfig.bottomOutConsecutiveFrames },
                            set: { val in
                                coordinator.updateConfig {
                                    $0.scrollConfig.bottomOutConsecutiveFrames = max(2, min(10, val))
                                }
                            }
                        ),
                        range: 2...10,
                        step: 1
                    )

                    glassDivider

                    toggleRow(
                        title: L10n.tr("settings.scrolling.exclude_sticky", languageOverride: lang),
                        subtitle: L10n.tr("settings.scrolling.exclude_sticky_desc", languageOverride: lang),
                        isOn: Binding(
                            get: { coordinator.config.scrollConfig.excludeStickyHeadersAndFooters },
                            set: { val in
                                coordinator.updateConfig { $0.scrollConfig.excludeStickyHeadersAndFooters = val }
                            }
                        )
                    )

                    HStack {
                        Spacer()
                        Button(L10n.tr("common.restore_defaults", languageOverride: lang)) {
                            coordinator.updateConfig { $0.scrollConfig = ScrollCaptureConfig() }
                        }
                        .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - 4. Pin Tab

    private var pinTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.pin.section_behavior", languageOverride: lang),
                guideTargetID: "pin.behavior"
            ) {
                VStack(spacing: 13) {
                    HStack {
                        Text(L10n.tr("settings.pin.double_click_action", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { coordinator.config.pinDoubleClickAction },
                            set: { act in coordinator.updateConfig { $0.pinDoubleClickAction = act } }
                        )) {
                            Text(L10n.tr("settings.pin.double_click.close_or_hide", languageOverride: lang))
                                .tag(PinDoubleClickAction.closeOrHide)
                            Text(L10n.tr("settings.pin.double_click.fold_thumbnail", languageOverride: lang))
                                .tag(PinDoubleClickAction.foldThumbnail)
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.pin.double_click_action", languageOverride: lang))
                        .frame(width: 224)
                    }

                    glassDivider

                    toggleRow(
                        title: L10n.tr("settings.pin.follow_all_spaces", languageOverride: lang),
                        isOn: Binding(
                            get: { coordinator.config.pinFollowAllSpacesByDefault },
                            set: { val in coordinator.updateConfig { $0.pinFollowAllSpacesByDefault = val } }
                        )
                    )

                    glassDivider

                    HStack(spacing: 12) {
                        Text(L10n.tr("settings.pin.default_opacity", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Slider(
                            value: Binding(
                                get: { coordinator.config.pinDefaultOpacity },
                                set: { val in coordinator.updateConfig { $0.pinDefaultOpacity = val } }
                            ),
                            in: 0.15...1.0,
                            step: 0.05
                        )
                        .frame(width: 164)
                        .accessibilityLabel(L10n.tr("settings.pin.default_opacity", languageOverride: lang))

                        Text("\(Int((coordinator.config.pinDefaultOpacity * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.inkStrong)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }

            settingsCard(
                title: L10n.tr("settings.pin.groups_management", languageOverride: lang),
                guideTargetID: "pin.groups"
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    ForEach(pinManager.groups) { group in
                        let isActive = pinManager.activeGroupId == group.id
                        let isDefaultGroup = (group.id == pinManager.groups.first?.id)
                        let groupPinCount = pinManager.pinCount(inGroup: group.id)
                        let displayName = group.name == PinGroupStore.defaultGroupName
                            ? L10n.tr("pin.group.default", languageOverride: lang)
                            : group.name
                        let isRenaming = (renamingGroupId == group.id)

                        HStack(spacing: 8) {
                            if isRenaming {
                                TextField(
                                    displayName,
                                    text: $renameDraft
                                )
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .onSubmit {
                                    commitRenameGroup(id: group.id)
                                }

                                Button {
                                    commitRenameGroup(id: group.id)
                                } label: {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(theme.teal)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.tr("common.save", languageOverride: lang))
                                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                Button {
                                    renamingGroupId = nil
                                    renameDraft = ""
                                } label: {
                                    Image(systemName: "xmark.circle")
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(theme.muted)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.tr("common.cancel", languageOverride: lang))
                            } else {
                                Button {
                                    pinManager.switchActiveGroup(id: group.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 13.5))
                                            .foregroundStyle(isActive ? theme.teal : theme.subtle)
                                        Text(displayName)
                                            .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                                            .foregroundStyle(theme.inkStrong)
                                        Text("\(groupPinCount)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(groupPinCount > 0 ? theme.teal : theme.subtle)
                                            .padding(.horizontal, 6.5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                groupPinCount > 0 ? theme.tealSoft : theme.surface.opacity(0.75),
                                                in: Capsule(style: .continuous)
                                            )
                                        if isActive {
                                            Text(L10n.pick(zh: "当前活跃", en: "Active", languageOverride: lang))
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(theme.teal)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(theme.tealSoft, in: Capsule(style: .continuous))
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                if !isDefaultGroup {
                                    Button {
                                        renamingGroupId = group.id
                                        renameDraft = group.name
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(theme.muted)
                                            .frame(width: 24, height: 24)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L10n.tr("common.edit", languageOverride: lang))
                                    .accessibilityLabel(
                                        L10n.pick(
                                            zh: "重命名分组 \(displayName)",
                                            en: "Rename group \(displayName)",
                                            languageOverride: lang
                                        )
                                    )
                                }

                                Button {
                                    pinManager.toggleGroupVisibility(id: group.id)
                                } label: {
                                    Image(systemName: group.isHidden ? "eye.slash" : "eye")
                                        .font(.system(size: 13))
                                        .foregroundStyle(group.isHidden ? theme.subtle : theme.muted)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    group.isHidden
                                        ? L10n.pick(zh: "显示分组 \(displayName)", en: "Show group \(displayName)", languageOverride: lang)
                                        : L10n.pick(zh: "隐藏分组 \(displayName)", en: "Hide group \(displayName)", languageOverride: lang)
                                )

                                if !isDefaultGroup && pinManager.groups.count > 1 {
                                    Button {
                                        if renamingGroupId == group.id {
                                            renamingGroupId = nil
                                            renameDraft = ""
                                        }
                                        pinManager.deleteGroup(id: group.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(theme.danger)
                                            .frame(width: 24, height: 24)
                                    }
                                    .buttonStyle(.plain)
                                    .help(L10n.tr("common.delete", languageOverride: lang))
                                    .accessibilityLabel(
                                        L10n.pick(
                                            zh: "删除分组 \(displayName)",
                                            en: "Delete group \(displayName)",
                                            languageOverride: lang
                                        )
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(
                            isActive ? theme.selectedRow : theme.surfaceSubtle.opacity(theme.isDark ? 0.65 : 0.80),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isActive ? theme.teal.opacity(0.32) : theme.line, lineWidth: 0.75)
                        )
                    }

                    glassDivider

                    HStack(spacing: 8) {
                        TextField(
                            L10n.pick(zh: "输入新分组名称…", en: "New group name…", languageOverride: lang),
                            text: $newGroupName
                        )
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addNewPinGroup() }

                        Button(L10n.tr("common.add", languageOverride: lang)) {
                            addNewPinGroup()
                        }
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme))
                        .disabled(newGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if pinManager.mouseThroughCount > 0 || pinManager.pinCount > 0 {
                        HStack(spacing: 8) {
                            if pinManager.mouseThroughCount > 0 {
                                Button(L10n.tr("menu.disable_all_mouse_through", languageOverride: lang)) {
                                    coordinator.disableAllMouseThrough()
                                }
                                .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                            }
                            if pinManager.pinCount > 0 {
                                Button(L10n.tr("menu.close_all_pins", languageOverride: lang)) {
                                    pinManager.closeAllPins()
                                }
                                .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                            }
                        }
                    }
                }
            }
        }
    }

    private func addNewPinGroup() {
        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pinManager.createGroup(name: trimmed)
        newGroupName = ""
    }

    private func commitRenameGroup(id: UUID) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pinManager.renameGroup(id: id, name: trimmed)
        renamingGroupId = nil
        renameDraft = ""
    }

    // MARK: - 5. Output Tab

    private var outputTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.output.section_export", languageOverride: lang),
                guideTargetID: "output.export"
            ) {
                VStack(spacing: 13) {
                    HStack {
                        Text(L10n.tr("settings.output.format", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { coordinator.config.exportFormat },
                            set: { fmt in coordinator.updateConfig { $0.exportFormat = fmt } }
                        )) {
                            Text("PNG").tag(ImageExportFormat.png)
                            Text("JPEG").tag(ImageExportFormat.jpeg)
                            Text("TIFF").tag(ImageExportFormat.tiff)
                        }
                        .labelsHidden()
                        .accessibilityLabel(L10n.tr("settings.output.format", languageOverride: lang))
                        .pickerStyle(.segmented)
                        .frame(width: 214)
                    }

                    glassDivider

                    HStack(spacing: 12) {
                        Text(L10n.tr("settings.output.jpeg_quality", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(coordinator.config.exportFormat == .jpeg ? theme.inkStrong : theme.muted)
                        Spacer()
                        Slider(
                            value: Binding(
                                get: { coordinator.config.jpegQuality },
                                set: { val in coordinator.updateConfig { $0.jpegQuality = val } }
                            ),
                            in: 0.3...1.0,
                            step: 0.02
                        )
                        .frame(width: 164)
                        .disabled(coordinator.config.exportFormat != .jpeg)
                        .accessibilityLabel(L10n.tr("settings.output.jpeg_quality", languageOverride: lang))

                        Text("\(Int((coordinator.config.jpegQuality * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(coordinator.config.exportFormat == .jpeg ? theme.inkStrong : theme.subtle)
                            .frame(width: 42, alignment: .trailing)
                    }

                    glassDivider

                    toggleRow(
                        title: L10n.tr("settings.output.downscale_1x", languageOverride: lang),
                        subtitle: L10n.tr("settings.output.downscale_1x_desc", languageOverride: lang),
                        isOn: Binding(
                            get: { coordinator.config.downscaleRetinaTo1x },
                            set: { val in coordinator.updateConfig { $0.downscaleRetinaTo1x = val } }
                        )
                    )
                }
            }

            settingsCard(
                title: L10n.tr("settings.output.section_archive", languageOverride: lang),
                guideTargetID: "output.archive"
            ) {
                VStack(alignment: .leading, spacing: 13) {
                    toggleRow(
                        title: L10n.tr("settings.output.auto_archive", languageOverride: lang),
                        isOn: Binding(
                            get: { coordinator.config.autoArchiveEnabled },
                            set: { val in coordinator.updateConfig { $0.autoArchiveEnabled = val } }
                        )
                    )

                    glassDivider

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.tr("settings.output.auto_archive_dir", languageOverride: lang))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.inkStrong)
                            Text(coordinator.config.autoArchiveDirectory)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(theme.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button(L10n.tr("settings.output.choose_folder", languageOverride: lang)) {
                            chooseArchiveFolder()
                        }
                        .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                    }

                    glassDivider

                    VStack(alignment: .leading, spacing: 7) {
                        Text(L10n.tr("settings.output.filename_template", languageOverride: lang))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(theme.inkStrong)

                        TextField(
                            "VelaShot_{date}_{time}_{w}x{h}",
                            text: Binding(
                                get: { coordinator.config.fileNameTemplate },
                                set: { val in coordinator.updateConfig { $0.fileNameTemplate = val } }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))

                        Text(L10n.tr("settings.output.filename_template_hint", languageOverride: lang))
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.muted)

                        // Live filename preview
                        HStack(spacing: 6) {
                            Text(L10n.pick(zh: "预览：", en: "Preview:", languageOverride: lang))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.muted)
                            Text(liveFilenamePreview)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.teal)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(theme.line, lineWidth: 0.65)
                        )
                    }
                }
            }
        }
    }

    private var liveFilenamePreview: String {
        FileNameTemplate.resolve(
            template: coordinator.config.fileNameTemplate,
            width: 1920,
            height: 1080,
            appName: "Safari",
            format: coordinator.config.exportFormat
        )
    }

    private func chooseArchiveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("common.ok", languageOverride: lang)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let home = NSHomeDirectory()
        let rawPath = url.path
        let displayPath: String
        if rawPath == home {
            displayPath = "~"
        } else if rawPath.hasPrefix(home + "/") {
            displayPath = "~" + rawPath.dropFirst(home.count)
        } else {
            displayPath = rawPath
        }
        coordinator.updateConfig { $0.autoArchiveDirectory = displayPath }
    }

    // MARK: - 6. Permissions Tab

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 10) {
                Text(L10n.tr("permission.subtitle", languageOverride: lang))
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L10n.tr("permission.action.recheck", languageOverride: lang)) {
                    permissionManager.refreshStatus()
                }
                .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                .velaShotGuideTarget("permissions.recheck")
            }

            // Screen Recording (Required)
            permissionCard(
                title: L10n.tr("permission.screen_recording.title", languageOverride: lang),
                badgeText: L10n.tr("permission.badge.required", languageOverride: lang),
                isRequired: true,
                isGranted: permissionManager.hasScreenRecording,
                description: L10n.tr("permission.screen_recording.desc", languageOverride: lang),
                extraNote: permissionManager.hasScreenRecording
                    ? nil
                    : L10n.tr("permission.screen_recording.prompt_needed", languageOverride: lang),
                onRequest: {
                    permissionManager.requestScreenRecordingPrompt()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        permissionManager.refreshStatus()
                    }
                },
                onOpenSettings: {
                    permissionManager.openScreenRecordingSettings()
                }
            )
            .velaShotGuideTarget("permissions.screen_recording")

            // Accessibility (Optional)
            permissionCard(
                title: L10n.tr("permission.accessibility.title", languageOverride: lang),
                badgeText: L10n.tr("permission.badge.optional", languageOverride: lang),
                isRequired: false,
                isGranted: permissionManager.hasAccessibility,
                description: L10n.tr("permission.accessibility.desc", languageOverride: lang),
                extraNote: L10n.tr("permission.accessibility.optional_note", languageOverride: lang),
                onRequest: {
                    permissionManager.requestAccessibilityPrompt()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        permissionManager.refreshStatus()
                    }
                },
                onOpenSettings: {
                    permissionManager.openAccessibilitySettings()
                }
            )

            // Relaunch hint & direct relaunch button when Screen Recording is missing
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.teal)
                Text(L10n.tr("permission.relaunch_hint", languageOverride: lang))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !permissionManager.hasScreenRecording {
                    Spacer(minLength: 6)
                    Button(L10n.tr("permission.relaunch_app", languageOverride: lang)) {
                        coordinator.relaunchApplication()
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.glassFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.glassRimGradient, lineWidth: 0.85)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.line, lineWidth: 0.6)
            )
        }
    }

    private func permissionCard(
        title: String,
        badgeText: String,
        isRequired: Bool,
        isGranted: Bool,
        description: String,
        extraNote: String?,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.inkStrong)

                Text(badgeText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isRequired ? theme.warning : theme.teal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(
                        isRequired ? theme.warningSoft : theme.tealSoft,
                        in: Capsule(style: .continuous)
                    )

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: isGranted ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 12))
                    Text(
                        isGranted
                            ? L10n.tr("permission.status.granted", languageOverride: lang)
                            : L10n.tr("permission.status.not_granted", languageOverride: lang)
                    )
                    .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(isGranted ? theme.success : (isRequired ? theme.warning : theme.muted))
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    isGranted
                        ? theme.successSoft
                        : (isRequired ? theme.warningSoft : theme.surfaceSubtle),
                    in: Capsule(style: .continuous)
                )
            }

            Text(description)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.ink)
                .fixedSize(horizontal: false, vertical: true)

            if let extraNote {
                Text(extraNote)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isRequired && !isGranted ? theme.warning : theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                if !isGranted {
                    Button(L10n.tr("permission.action.request", languageOverride: lang), action: onRequest)
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme))
                }
                Button(L10n.tr("permission.action.open_settings", languageOverride: lang), action: onOpenSettings)
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
            }
            .padding(.top, 2)
        }
        .liquidGlassCard(theme: theme, cornerRadius: 14, padding: 16)
    }

    // MARK: - 7. Updates Tab

    private var updatesTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(title: L10n.tr("update.title", languageOverride: lang)) {
                VStack(alignment: .leading, spacing: 13) {
                    VStack(alignment: .leading, spacing: 13) {
                        toggleRow(
                            title: L10n.tr("update.auto_check", languageOverride: lang),
                            subtitle: L10n.tr("update.auto_check_desc", languageOverride: lang),
                            isOn: Binding(
                                get: { coordinator.config.autoCheckForUpdates },
                                set: { val in
                                    coordinator.updateConfig { $0.autoCheckForUpdates = val }
                                    updateManager.rescheduleAutoCheck()
                                }
                            )
                        )

                        glassDivider

                        HStack {
                            Text(L10n.pick(zh: "检查频率", en: "Check Interval", languageOverride: lang))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(coordinator.config.autoCheckForUpdates ? theme.inkStrong : theme.muted)
                            Spacer()
                            Picker("", selection: Binding(
                                get: {
                                    let hours = updateManager.checkIntervalHours
                                    return [12, 24, 72].contains(hours) ? hours : 24
                                },
                                set: { hours in
                                    updateManager.setCheckIntervalHours(hours)
                                }
                            )) {
                                Text(L10n.pick(zh: "每 12 小时", en: "Every 12h", languageOverride: lang)).tag(12)
                                Text(L10n.pick(zh: "每 24 小时", en: "Every 24h", languageOverride: lang)).tag(24)
                                Text(L10n.pick(zh: "每 72 小时", en: "Every 72h", languageOverride: lang)).tag(72)
                            }
                            .labelsHidden()
                            .accessibilityLabel(L10n.pick(zh: "检查频率", en: "Check Interval", languageOverride: lang))
                            .pickerStyle(.segmented)
                            .frame(width: 244)
                            .disabled(!coordinator.config.autoCheckForUpdates)
                        }

                        glassDivider

                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(L10n.tr("update.current_version", languageOverride: lang))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(theme.inkStrong)
                                    Text("v\(coordinator.appVersionString) (\(L10n.tr("common.build", languageOverride: lang)) \(coordinator.appBuildNumber))")
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(theme.inkStrong)
                                        .textSelection(.enabled)
                                }
                                Text(lastCheckedSummary)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(theme.muted)
                            }
                            Spacer()
                            Button(L10n.tr("update.check_now", languageOverride: lang)) {
                                updateManager.checkForUpdates(userInitiated: true)
                            }
                            .buttonStyle(VelaPrimaryButtonStyle(theme: theme))
                            .disabled(updateManager.state.isBusy || updateManager.state.isReadyToInstall)
                        }
                    }
                    .velaShotGuideTarget("updates.controls")

                    glassDivider

                    updateStatusBody

                    if let notice = updateManager.actionNotice {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.warning)
                            Text(notice)
                                .font(.system(size: 11.5))
                                .foregroundStyle(theme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.warningSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }

            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.teal)
                    .padding(.top, 1)
                Text(L10n.tr("update.security_note", languageOverride: lang))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.glassFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.glassRimGradient, lineWidth: 0.85)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.line, lineWidth: 0.6)
            )
        }
    }

    @ViewBuilder
    private var updateStatusBody: some View {
        switch updateManager.state {
        case .idle:
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("update.security_note", languageOverride: lang))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let skipped = updateManager.skippedUpdateVersion {
                    skippedVersionRestoreRow(skipped)
                }
            }

        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("update.status.checking", languageOverride: lang))
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.muted)
            }

        case .upToDate:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14.5))
                        .foregroundStyle(theme.success)
                    Text(L10n.tr("update.status.up_to_date", languageOverride: lang))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.inkStrong)
                }
                if let skipped = updateManager.skippedUpdateVersion {
                    skippedVersionRestoreRow(skipped)
                }
            }

        case .comingSoon(let info):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "clock.badge.checkmark")
                        .font(.system(size: 14.5))
                        .foregroundStyle(theme.teal)
                    Text(L10n.pick(zh: "新版本即将上线", en: "New Release Coming Soon", languageOverride: lang))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.inkStrong)
                    Text("v\(info.version.description)")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.teal)
                }

                let notes = info.localizedReleaseNotes(for: resolvedLang)
                if !notes.isEmpty {
                    releaseNotesBox(notes)
                }

                if let url = info.downloadPageURL {
                    Button(L10n.tr("update.action.download_page", languageOverride: lang)) {
                        updateManager.openDownloadPage(url: url)
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                }
            }

        case .incompatibleOS(let requiredOS, let release):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.warning)
                    Text(
                        L10n.pick(
                            zh: "发现新版本 v\(release.version.description)（需要 macOS \(requiredOS.description) 或更高版本）",
                            en: "Update v\(release.version.description) requires macOS \(requiredOS.description) or later.",
                            languageOverride: lang
                        )
                    )
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.inkStrong)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let url = release.downloadPageURL {
                    Button(L10n.tr("update.action.download_page", languageOverride: lang)) {
                        updateManager.openDownloadPage(url: url)
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                }
            }

        case .updateAvailable(let release):
            VStack(alignment: .leading, spacing: 11) {
                releaseHeaderStrip(release)

                let notes = release.localizedReleaseNotes(for: resolvedLang)
                if !notes.isEmpty {
                    releaseNotesBox(notes)
                }

                HStack(spacing: 8) {
                    Button(L10n.tr("update.action.download", languageOverride: lang)) {
                        updateManager.downloadUpdate()
                    }
                    .buttonStyle(VelaPrimaryButtonStyle(theme: theme))

                    if !release.mandatory {
                        Button(L10n.tr("update.action.skip_version", languageOverride: lang)) {
                            updateManager.skipUpdate(release)
                        }
                        .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                    }

                    Spacer()

                    if let url = release.downloadPageURL {
                        Button(L10n.tr("update.action.download_page", languageOverride: lang)) {
                            updateManager.openDownloadPage(url: url)
                        }
                        .buttonStyle(.link)
                    }
                }
            }

        case .downloading(let release, let progress):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("\(L10n.tr("update.status.downloading", languageOverride: lang)) v\(release.version.description)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.inkStrong)
                    Spacer()
                    Text(formatDownloadProgress(progress))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(theme.muted)
                }

                if let fraction = progress.fraction {
                    ProgressView(value: fraction).progressViewStyle(.linear)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }

                HStack {
                    sha256Badge(release.sha256)
                    Spacer()
                    Button(L10n.tr("common.cancel", languageOverride: lang)) {
                        updateManager.cancelDownload()
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                }
            }

        case .verifying(let release):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.format("update.status.verifying", languageOverride: lang, release.version.description))
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(theme.inkStrong)
            }

        case .readyToInstall(let release, _, let verifiedSHA256):
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(theme.teal)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("\(L10n.tr("update.status.ready", languageOverride: lang)) · VelaShot")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.inkStrong)
                            Text("v\(release.version.description)")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.teal)
                        }
                        sha256Badge(
                            verifiedSHA256,
                            prefixLabel: L10n.tr("update.sha256_verified", languageOverride: lang),
                            accentColor: theme.teal
                        )
                    }
                    Spacer()
                }

                let notes = release.localizedReleaseNotes(for: resolvedLang)
                if !notes.isEmpty {
                    releaseNotesBox(notes)
                }

                HStack(spacing: 8) {
                    Button(L10n.tr("update.action.install_relaunch", languageOverride: lang)) {
                        updateManager.installAndRelaunch()
                    }
                    .buttonStyle(VelaPrimaryButtonStyle(theme: theme))

                    Button(L10n.tr("common.reveal_in_finder", languageOverride: lang)) {
                        updateManager.revealDownloadedPackage()
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                }
            }

        case .installing(let release):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.format("update.status.installing", languageOverride: lang, release.version.description))
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(theme.inkStrong)
            }

        case .manualInstallRequired(let release, _, let message):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.teal)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    Button(L10n.tr("common.reveal_in_finder", languageOverride: lang)) {
                        updateManager.revealDownloadedPackage()
                    }
                    .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                    if let url = release.downloadPageURL {
                        Button(L10n.tr("update.action.download_page", languageOverride: lang)) {
                            updateManager.openDownloadPage(url: url)
                        }
                        .buttonStyle(.link)
                    }
                }
            }

        case .failed(let message, let release, let downloadPageURL):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.danger)
                    Text(L10n.format("update.status.error", languageOverride: lang, message))
                        .font(.system(size: 12))
                        .foregroundStyle(theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.dangerSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                FlowWrapLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                    if release != nil {
                        Button(L10n.tr("common.retry", languageOverride: lang)) {
                            updateManager.downloadUpdate()
                        }
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme))

                        if updateManager.revealableDownloadedPackageURL != nil {
                            Button(L10n.tr("common.reveal_in_finder", languageOverride: lang)) {
                                updateManager.revealDownloadedPackage()
                            }
                            .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                        }
                    } else {
                        Button(L10n.tr("common.retry", languageOverride: lang)) {
                            updateManager.checkForUpdates(userInitiated: true)
                        }
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme))
                    }
                    if let url = downloadPageURL {
                        Button(L10n.tr("update.action.download_page", languageOverride: lang)) {
                            updateManager.openDownloadPage(url: url)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
    }

    /// Deterministic scrollable release-notes container (strictly avoids `ViewThatFits` to prevent macOS AttributeGraph hangs).
    private func releaseNotesBox(_ notes: String) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            Text(notes)
                .font(.system(size: 12))
                .foregroundStyle(theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(minHeight: 54, maxHeight: 140)
        .padding(11)
        .background(theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.line, lineWidth: 0.75)
        )
    }

    private func releaseHeaderStrip(_ release: UpdateReleaseInfo) -> some View {
        FlowWrapLayout(horizontalSpacing: 8, verticalSpacing: 6) {
            Text("v\(release.version.description)")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.teal)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(theme.tealSoft, in: Capsule(style: .continuous))

            if let build = release.build {
                Text("\(L10n.tr("common.build", languageOverride: lang)) \(build)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.muted)
            }

            if release.mandatory {
                Text(L10n.pick(zh: "重要更新", en: "Important", languageOverride: lang))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.danger)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(theme.dangerSoft, in: Capsule(style: .continuous))
            }

            if let size = release.sizeBytes, size > 0 {
                Text(formatByteCount(size))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.muted)
            }

            sha256Badge(release.sha256)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func skippedVersionRestoreRow(_ skipped: String) -> some View {
        HStack(spacing: 6) {
            Text(L10n.pick(zh: "已跳过版本", en: "Skipped version", languageOverride: lang))
                .font(.system(size: 11.5))
                .foregroundStyle(theme.subtle)
            Text(SemanticVersion.formatSkippedTokenForDisplay(skipped))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(theme.muted)
            Button(L10n.pick(zh: "恢复提醒", en: "Restore", languageOverride: lang)) {
                updateManager.clearSkippedVersion()
            }
            .font(.system(size: 11.5))
            .buttonStyle(.link)
        }
    }

    private func sha256Badge(
        _ fullSHA256: String,
        prefixLabel: String? = nil,
        accentColor: Color? = nil
    ) -> some View {
        let shortHex = String(fullSHA256.prefix(12))
        let isCopied = copiedSHA256 == fullSHA256
        let labelText = prefixLabel != nil
            ? "\(prefixLabel!) (\(shortHex)…)"
            : "SHA-256: \(shortHex)…"

        return HStack(spacing: 5) {
            Text(labelText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(accentColor ?? theme.subtle)
                .lineLimit(1)
                .help(fullSHA256)

            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(fullSHA256, forType: .string)
                copiedSHA256 = fullSHA256
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if copiedSHA256 == fullSHA256 {
                        copiedSHA256 = nil
                    }
                }
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isCopied ? theme.teal : (accentColor ?? theme.subtle))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.pick(zh: "复制完整 SHA-256", en: "Copy full SHA-256", languageOverride: lang))
        }
    }

    // MARK: - 8. About Tab

    private var aboutTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsCard(
                title: L10n.tr("settings.about.title", languageOverride: lang),
                guideTargetID: "about.hero"
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 16) {
                        velaShotBrandImage("VelaShotMark")
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(theme.glassRimGradient, lineWidth: 1.0)
                            )
                            .shadow(color: theme.glassShadow, radius: 10, x: 0, y: 4)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 5) {
                            Text(L10n.tr("app.name", languageOverride: lang))
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(theme.inkStrong)

                            HStack(spacing: 5) {
                                Text("\(L10n.tr("common.version", languageOverride: lang)) \(coordinator.appVersionString)")
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.muted)
                                    .textSelection(.enabled)
                                Text("(\(L10n.tr("common.build", languageOverride: lang)) \(coordinator.appBuildNumber))")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(theme.muted)
                                    .textSelection(.enabled)
                                Text("· VelaCloud Infrastructure LLC")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.muted)
                            }

                            Text(L10n.tr("settings.about.subtitle", languageOverride: lang))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.teal)
                                .fixedSize(horizontal: false, vertical: true)

                            Text(L10n.tr("settings.about.license", languageOverride: lang))
                                .font(.system(size: 11.5))
                                .foregroundStyle(theme.muted)
                        }
                        Spacer()
                    }

                    glassDivider

                    Text(L10n.tr("settings.about.privacy_statement", languageOverride: lang))
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button(L10n.tr("settings.about.website", languageOverride: lang)) {
                            if let url = URL(string: "https://velacloud.app/") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme))

                        Button("GitHub") {
                            if let url = URL(string: "https://github.com/velacloud-app/VelaShot") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                    }
                }
            }

            settingsCard(
                title: L10n.tr("settings.about.shortcuts_reference", languageOverride: lang),
                guideTargetID: "about.shortcuts"
            ) {
                VStack(alignment: .leading, spacing: 9) {
                    shortcutTipRow(
                        coordinator.config.areaCaptureHotkey.displayLabel,
                        L10n.tr("menu.capture_area", languageOverride: lang)
                    )
                    shortcutTipRow(
                        coordinator.config.scrollCaptureHotkey.displayLabel,
                        L10n.tr("menu.capture_scroll", languageOverride: lang)
                    )
                    shortcutTipRow(
                        coordinator.config.ocrHotkey.displayLabel,
                        L10n.tr("menu.capture_ocr", languageOverride: lang)
                    )
                    shortcutTipRow(
                        coordinator.config.pinHotkey.displayLabel,
                        L10n.tr("menu.pin_clipboard", languageOverride: lang)
                    )
                    shortcutTipRow(
                        coordinator.config.toggleMouseThroughHotkey.displayLabel,
                        L10n.tr("menu.disable_all_mouse_through", languageOverride: lang)
                    )
                    glassDivider.padding(.vertical, 2)
                    shortcutTipRow("C / Shift", L10n.tr("overlay.color.copy", languageOverride: lang) + " · " + L10n.tr("overlay.color.switch_format", languageOverride: lang))
                    shortcutTipRow("↑↓←→ / WASD", L10n.tr("overlay.hint.nudge_pixels", languageOverride: lang))
                    shortcutTipRow(", / .", L10n.tr("overlay.hint.history_playback", languageOverride: lang))
                    shortcutTipRow(
                        L10n.tr("settings.capture.multi_window_key", languageOverride: lang),
                        L10n.tr("overlay.hint.multi_window_shift", languageOverride: lang)
                    )
                    shortcutTipRow("Space", L10n.tr("scroll.hint.space_auto_scroll", languageOverride: lang))
                }
            }
        }
    }

    // MARK: - Interactive Spotlight Walkthrough Controls

    private func evaluateInitialGuideIfNeeded() {
        guard !evaluatedInitialGuide else { return }
        evaluatedInitialGuide = true
        if !guideDismissed && !showingGuide && coordinator.selectedSettingsTab == .general {
            presentGuide(stepID: nil)
        }
    }

    private func consumePendingGuideRequestIfNeeded() {
        guard let request = coordinator.pendingGuideRequest else { return }
        coordinator.pendingGuideRequest = nil
        evaluatedInitialGuide = true
        presentGuide(stepID: request.stepID)
    }

    private func presentGuide(stepID: String?) {
        stopHotkeyRecording()
        NSApp.keyWindow?.makeFirstResponder(nil)
        let targetIndex = stepID.flatMap { VelaShotOperationGuide.stepIndex(forID: $0) } ?? 0
        showingGuide = true
        selectGuideStep(targetIndex)
    }

    private func selectGuideStep(_ index: Int) {
        let clamped = VelaShotOperationGuide.clampedIndex(index)
        guideStepIndex = clamped
        let step = VelaShotOperationGuide.steps[clamped]
        if let targetTab = SettingsTab(rawValue: step.page), coordinator.selectedSettingsTab != targetTab {
            coordinator.selectedSettingsTab = targetTab
        }
        guideScrollResetToken = UUID()
        guideAnchors.scheduleSettleRefreshes()
    }

    private func dismissGuide() {
        guideDismissed = true
        showingGuide = false
    }

    // MARK: - Formatting & Layout Helpers

    private static let zhDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let enDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let byteCountFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var lastCheckedSummary: String {
        guard let date = updateManager.lastCheckedAt else {
            return L10n.tr("update.last_checked_never", languageOverride: lang)
        }
        let formatter = resolvedLang.lowercased().hasPrefix("zh") ? Self.zhDateFormatter : Self.enDateFormatter
        return L10n.format("update.last_checked", languageOverride: lang, formatter.string(from: date))
    }

    private func formatByteCount(_ bytes: Int64) -> String {
        Self.byteCountFormatter.string(fromByteCount: bytes)
    }

    private func formatDownloadProgress(_ progress: UpdateDownloadProgress) -> String {
        let received = formatByteCount(progress.bytesReceived)
        if let total = progress.totalBytes {
            let totalStr = formatByteCount(total)
            if let pct = progress.percentInt {
                return "\(received) / \(totalStr) (\(pct)%)"
            }
            return "\(received) / \(totalStr)"
        }
        return received
    }

    private var glassDivider: some View {
        Rectangle()
            .fill(theme.line)
            .frame(height: 0.75)
    }

    @ViewBuilder
    private func settingsCard<Content: View>(
        title: String,
        guideTargetID: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.muted)
                .padding(.leading, 4)
            if let guideTargetID {
                content()
                    .liquidGlassCard(theme: theme, cornerRadius: 14, padding: 16)
                    .velaShotGuideTarget(guideTargetID)
            } else {
                content()
                    .liquidGlassCard(theme: theme, cornerRadius: 14, padding: 16)
            }
        }
    }

    private func toggleRow(title: String, subtitle: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.inkStrong)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel(title)
        }
    }

    private func stepperRow(
        title: String,
        valueText: String,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int
    ) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.inkStrong)
            Spacer()
            Stepper(value: value, in: range, step: step) {
                Text(valueText)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.inkStrong)
                    .frame(minWidth: 74, alignment: .trailing)
            }
            .accessibilityLabel(title)
        }
    }

    private func shortcutTipRow(_ key: String, _ desc: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            HStack {
                Text(key)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.teal)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(theme.panelBorder, lineWidth: 0.7)
                    )
                Spacer(minLength: 0)
            }
            .frame(width: 112, alignment: .leading)

            Text(desc)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
    }
}

// MARK: - Apple-Style Tinted Icon Badge & Frosted Sidebar Row

private struct SettingsTabIconBadge: View {
    let tab: SettingsTab
    let size: CGFloat
    let isOnActiveSelection: Bool

    var body: some View {
        let radius = max(6, size * 0.28)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if isOnActiveSelection {
                shape
                    .fill(Color.white.opacity(0.24))
                    .overlay(
                        shape
                            .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7)
                    )
            } else {
                shape
                    .fill(tab.badgeGradient)
                    .overlay(
                        shape
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.38), Color.white.opacity(0.06)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: tab.badgeShadowColor, radius: size * 0.14, x: 0, y: 1.5)
            }

            Image(systemName: tab.symbolName)
                .font(.system(size: size * 0.50, weight: .semibold))
                .foregroundStyle(Color.white)
        }
        .frame(width: size, height: size)
    }
}

private struct SidebarTabRow: View {
    let tab: SettingsTab
    let title: String
    let isSelected: Bool
    let statusDotColor: Color?
    let statusDotAccessibilityLabel: String?
    let theme: VelaShotTheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let capsuleShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                SettingsTabIconBadge(tab: tab, size: 22, isOnActiveSelection: isSelected)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? theme.onAccent : (isHovered ? theme.inkStrong : theme.ink))
                    .lineLimit(1)

                Spacer()

                if let dotColor = statusDotColor, let dotLabel = statusDotAccessibilityLabel {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7.5, height: 7.5)
                        .overlay(
                            Circle()
                                .strokeBorder(isSelected ? Color.white.opacity(0.92) : Color.clear, lineWidth: 1.25)
                        )
                        .accessibilityLabel(dotLabel)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .background {
                if isSelected {
                    capsuleShape
                        .fill(theme.accentGradient)
                        .overlay(
                            capsuleShape
                                .strokeBorder(theme.specularGlossBorder, lineWidth: 0.9)
                        )
                        .shadow(color: theme.accentGlowShadow.opacity(0.65), radius: 6, x: 0, y: 2)
                } else if isHovered {
                    capsuleShape
                        .fill(theme.selectedRow.opacity(0.75))
                        .overlay(
                            capsuleShape
                                .strokeBorder(theme.line, lineWidth: 0.6)
                        )
                }
            }
            .contentShape(capsuleShape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Live Global Hotkey Recorder Keycap Pill

private struct HotkeyRecorderButton: View {
    let title: String
    let hotkey: HotkeyConfig
    let isRecording: Bool
    let languageOverride: String?
    let theme: VelaShotTheme
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: onToggle) {
            Text(
                isRecording
                    ? L10n.tr("settings.hotkeys.record_placeholder", languageOverride: languageOverride)
                    : hotkey.displayLabel
            )
            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
            .foregroundStyle(isRecording ? theme.teal : theme.inkStrong)
            .padding(.horizontal, 13)
            .frame(minWidth: 96, minHeight: 30, maxHeight: 30)
            .background(
                (isRecording ? theme.tealSoft : (isHovered ? theme.selectedRow.opacity(0.75) : theme.glassFill)),
                in: shape
            )
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape
                    .strokeBorder(theme.glassRimGradient, lineWidth: 0.85)
            )
            .overlay(
                shape
                    .strokeBorder(
                        isRecording ? theme.teal : (isHovered ? theme.teal.opacity(0.45) : theme.panelBorder),
                        lineWidth: isRecording ? 1.5 : 0.8
                    )
            )
            .shadow(
                color: isRecording ? theme.accentGlowShadow.opacity(0.65) : theme.glassShadow,
                radius: isRecording ? 7 : 3,
                x: 0,
                y: isRecording ? 2 : 1.5
            )
            .animation(.easeOut(duration: 0.14), value: isRecording)
            .animation(.easeOut(duration: 0.14), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(
            isRecording
                ? "\(title): \(L10n.tr("settings.hotkeys.record_placeholder", languageOverride: languageOverride))"
                : "\(title): \(hotkey.displayLabel)"
        )
    }
}
