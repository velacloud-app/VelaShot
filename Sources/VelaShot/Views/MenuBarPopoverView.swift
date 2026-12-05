import SwiftUI
import VelaShotCore

public struct MenuBarPopoverView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var permissionManager: PermissionManager
    @EnvironmentObject var pinManager: PinManager
    @EnvironmentObject var updateManager: UpdateManager
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.dismiss) private var dismiss

    @State private var isUpdatePillHovered = false
    @State private var isAddingGroup = false
    @State private var newGroupName = ""

    public let openSettings: (SettingsTab) -> Void
    public let openOperationGuide: () -> Void
    public let openUpdateSettings: (Bool) -> Void
    public let quitApp: () -> Void
    public let onDismiss: (() -> Void)?

    public init(
        openSettings: @escaping (SettingsTab) -> Void,
        openOperationGuide: @escaping () -> Void = {},
        openUpdateSettings: @escaping (Bool) -> Void,
        quitApp: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.openSettings = openSettings
        self.openOperationGuide = openOperationGuide
        self.openUpdateSettings = openUpdateSettings
        self.quitApp = quitApp
        self.onDismiss = onDismiss
    }

    private func closePopover() {
        onDismiss?()
        dismiss()
    }

    private var theme: VelaShotTheme {
        VelaShotTheme.resolved(for: coordinator.config.appearanceMode, systemIsDark: systemScheme == .dark)
    }

    private var lang: String? {
        coordinator.config.languageOverride
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 11) {
                headerSection
                statusBannersSection
                controlCenterGridSection
                compactActionsStrip
                pasteGroupsGlassCard
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(theme.line)
                .frame(height: 0.75)

            footerActionsSection
        }
        .frame(width: 320)
        .background(
            LinearGradient(
                colors: [
                    theme.heroBannerTop.opacity(theme.isDark ? 0.56 : 0.62),
                    theme.canvas.opacity(theme.isDark ? 0.52 : 0.58)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .background(.regularMaterial)
        .tint(theme.teal)
        .onAppear {
            permissionManager.refreshStatus()
        }
    }

    // MARK: - Minimal Liquid Glass Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            velaShotBrandImage("VelaShotMark")
                .resizable()
                .interpolation(.high)
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(theme.glassRimGradient, lineWidth: 0.85)
                )
                .shadow(color: theme.glassShadow, radius: 5, x: 0, y: 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("app.name", languageOverride: lang))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(theme.inkStrong)
                Text(L10n.tr("app.tagline", languageOverride: lang))
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.muted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            Text("v\(coordinator.appVersionString)")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(theme.glassFill, in: Capsule(style: .continuous))
                .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(theme.glassRimGradient, lineWidth: 0.75)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(theme.line, lineWidth: 0.5)
                )
        }
        .padding(.horizontal, 2)
    }

    // MARK: - Conditional Status & Alert Glass Capsules

    @ViewBuilder
    private var statusBannersSection: some View {
        let hasAnyBanner = !permissionManager.hasScreenRecording
            || !coordinator.conflictedHotkeys.isEmpty
            || pinManager.soloItemId != nil
            || pinManager.mouseThroughCount > 0
            || popoverUpdatePillTitle != nil

        if hasAnyBanner {
            VStack(spacing: 7) {
                // Missing Screen Recording permission warning banner
                if !permissionManager.hasScreenRecording {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.warning)
                                .padding(.top, 1)
                            Text(L10n.tr("permission.screen_recording.prompt_needed", languageOverride: lang))
                                .font(.system(size: 11))
                                .foregroundStyle(theme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: 6) {
                            Button(L10n.tr("permission.action.open_settings", languageOverride: lang)) {
                                closePopover()
                                permissionManager.openScreenRecordingSettings()
                            }
                            .buttonStyle(VelaPrimaryButtonStyle(theme: theme, compact: true))

                            Button(L10n.tr("permission.action.recheck", languageOverride: lang)) {
                                permissionManager.refreshStatus()
                            }
                            .buttonStyle(VelaSecondaryButtonStyle(theme: theme))
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.warningSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.warning.opacity(0.35), lineWidth: 0.85)
                    )
                }

                // Hotkey conflict warning banner
                if !coordinator.conflictedHotkeys.isEmpty {
                    Button {
                        closePopover()
                        openSettings(.hotkeys)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "keyboard.badge.ellipsis")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(theme.warning)
                            Text(L10n.tr("settings.hotkeys.conflict_warning", languageOverride: lang))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(theme.warning)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.warningSoft, in: Capsule(style: .continuous))
                        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(theme.warning.opacity(0.35), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }

                // Prominent Solo mode banner whenever Solo focus is active
                if let soloId = pinManager.soloItemId {
                    HStack(spacing: 7) {
                        Image(systemName: "eye.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.teal)
                        Text(L10n.tr("pin.solo.banner", languageOverride: lang))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button(L10n.tr("pin.exit_solo", languageOverride: lang)) {
                            pinManager.toggleSolo(itemId: soloId)
                        }
                        .buttonStyle(VelaPrimaryButtonStyle(theme: theme, compact: true))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.tealSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.teal.opacity(0.40), lineWidth: 0.9)
                    )
                }

                // Prominent Mouse-Through escape hatch whenever any pin has mouse-through enabled
                if pinManager.mouseThroughCount > 0 {
                    Button {
                        coordinator.disableAllMouseThrough()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "hand.raised.slash.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.warning)
                            Text(L10n.tr("menu.disable_all_mouse_through", languageOverride: lang))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(theme.inkStrong)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                            Text("\(pinManager.mouseThroughCount)")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(theme.warning)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(theme.surface.opacity(0.92), in: Capsule(style: .continuous))
                            Spacer(minLength: 4)
                            Text(coordinator.config.toggleMouseThroughHotkey.displayLabel)
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(theme.warning)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.warningSoft, in: Capsule(style: .continuous))
                        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(theme.warning.opacity(0.48), lineWidth: 0.95)
                        )
                    }
                    .buttonStyle(.plain)
                }

                // Subtle update pill when an actionable update is present
                if let updatePillTitle = popoverUpdatePillTitle {
                    Button {
                        closePopover()
                        openUpdateSettings(false)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: popoverUpdatePillSymbol)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(theme.teal)
                            Text(updatePillTitle)
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(theme.inkStrong)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.teal)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isUpdatePillHovered ? theme.selectedRow : theme.tealSoft,
                            in: Capsule(style: .continuous)
                        )
                        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(theme.teal.opacity(isUpdatePillHovered ? 0.55 : 0.34), lineWidth: 0.85)
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { isUpdatePillHovered = $0 }
                }
            }
        }
    }

    // MARK: - 2×2 Bento Glass Control-Center Tile Grid

    private var controlCenterGridSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                BentoHeroGlassTile(
                    title: L10n.tr("menu.capture_area", languageOverride: lang),
                    symbol: "viewfinder",
                    shortcut: coordinator.config.areaCaptureHotkey.displayLabel,
                    gradient: theme.heroLiquidBlueGradient,
                    glowColor: Color(.sRGB, red: 0.0, green: 102.0 / 255.0, blue: 229.0 / 255.0, opacity: theme.isDark ? 0.42 : 0.28),
                    theme: theme
                ) {
                    closePopover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        coordinator.startAreaCapture()
                    }
                }

                BentoHeroGlassTile(
                    title: L10n.tr("menu.capture_scroll", languageOverride: lang),
                    symbol: "arrow.up.and.down.text.horizontal",
                    shortcut: coordinator.config.scrollCaptureHotkey.displayLabel,
                    gradient: theme.heroSkyIndigoGradient,
                    glowColor: Color(.sRGB, red: 59.0 / 255.0, green: 91.0 / 255.0, blue: 255.0 / 255.0, opacity: theme.isDark ? 0.40 : 0.26),
                    theme: theme
                ) {
                    closePopover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        coordinator.startScrollingCapture()
                    }
                }
            }

            HStack(spacing: 8) {
                BentoFrostedGlassTile(
                    title: L10n.tr("menu.capture_ocr", languageOverride: lang),
                    symbol: "text.viewfinder",
                    shortcut: coordinator.config.ocrHotkey.displayLabel,
                    badgeForeground: theme.teal,
                    badgeBackground: theme.tealSoft,
                    theme: theme
                ) {
                    closePopover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        coordinator.startOCRCapture()
                    }
                }

                BentoFrostedGlassTile(
                    title: L10n.tr("menu.pin_clipboard", languageOverride: lang),
                    symbol: "pin.fill",
                    shortcut: coordinator.config.pinHotkey.displayLabel,
                    badgeForeground: theme.indigo,
                    badgeBackground: theme.indigoSoft,
                    theme: theme
                ) {
                    closePopover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        coordinator.pinClipboard()
                    }
                }
            }
        }
    }

    // MARK: - Compact Frosted Glass Pill Strip

    private var compactActionsStrip: some View {
        HStack(spacing: 6) {
            PopoverCompactPillButton(
                title: L10n.pick(zh: "延时 3s", en: "3s Delay", languageOverride: lang),
                symbol: "timer",
                theme: theme
            ) {
                closePopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    coordinator.startDelayedCapture(seconds: 3)
                }
            }
            .help(L10n.tr("menu.capture_delay_3s", languageOverride: lang))

            PopoverCompactPillButton(
                title: L10n.pick(zh: "延时 5s", en: "5s Delay", languageOverride: lang),
                symbol: "timer",
                theme: theme
            ) {
                closePopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    coordinator.startDelayedCapture(seconds: 5)
                }
            }
            .help(L10n.tr("menu.capture_delay_5s", languageOverride: lang))

            PopoverCompactPillButton(
                title: L10n.pick(zh: "重复上次", en: "Repeat", languageOverride: lang),
                symbol: "arrow.counterclockwise",
                disabled: !coordinator.hasLastSelection,
                theme: theme
            ) {
                closePopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    coordinator.repeatLastCapture()
                }
            }
            .help(L10n.tr("menu.capture_repeat_last", languageOverride: lang))
        }
    }

    // MARK: - Paste Groups Frosted Glass Card

    private var pasteGroupsGlassCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.teal)
                Text(L10n.tr("menu.paste_groups", languageOverride: lang))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.muted)

                Text("\(pinManager.pinCount)")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(pinManager.pinCount > 0 ? theme.teal : theme.subtle)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 1.5)
                    .background(
                        pinManager.pinCount > 0 ? theme.tealSoft : theme.surfaceSubtle,
                        in: Capsule(style: .continuous)
                    )

                Spacer()

                if pinManager.pinCount > 0 {
                    Button {
                        pinManager.closeAllPins()
                    } label: {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.muted)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("menu.close_all_pins", languageOverride: lang))
                    .accessibilityLabel(L10n.tr("menu.close_all_pins", languageOverride: lang))
                }

                Button {
                    isAddingGroup.toggle()
                    if !isAddingGroup {
                        newGroupName = ""
                    }
                } label: {
                    Image(systemName: isAddingGroup ? "minus.circle.fill" : "plus.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.teal)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(
                    isAddingGroup
                        ? L10n.tr("a11y.cancel_new_group", languageOverride: lang)
                        : L10n.tr("menu.paste_groups.new", languageOverride: lang)
                )
                .accessibilityLabel(
                    isAddingGroup
                        ? L10n.tr("a11y.cancel_new_group", languageOverride: lang)
                        : L10n.tr("menu.paste_groups.new", languageOverride: lang)
                )
            }

            if isAddingGroup {
                HStack(spacing: 6) {
                    TextField(
                        L10n.pick(zh: "分组名称…", en: "Group name…", languageOverride: lang),
                        text: $newGroupName
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        commitNewGroup()
                    }

                    Button(L10n.tr("common.add", languageOverride: lang)) {
                        commitNewGroup()
                    }
                    .buttonStyle(VelaPrimaryButtonStyle(theme: theme, compact: true))
                }
            }

            if pinManager.canReopenLastClosedPin {
                Button {
                    _ = pinManager.reopenLastClosedPin()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.teal)
                        Text(L10n.tr("pin.reopen_last", languageOverride: lang))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.inkStrong)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(theme.tealSoft.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.teal.opacity(0.28), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 4) {
                ForEach(pinManager.groups) { group in
                    let isActive = pinManager.activeGroupId == group.id
                    let groupPinCount = pinManager.pinCount(inGroup: group.id)
                    let displayName = group.name == PinGroupStore.defaultGroupName
                        ? L10n.tr("pin.group.default", languageOverride: lang)
                        : group.name
                    HStack(spacing: 6) {
                        Button {
                            pinManager.switchActiveGroup(id: group.id)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(isActive ? theme.teal : theme.subtle)
                                Text(displayName)
                                    .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                                    .foregroundStyle(group.isHidden ? theme.subtle : theme.inkStrong)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                Text("\(groupPinCount)")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(groupPinCount > 0 ? theme.teal : theme.subtle)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        groupPinCount > 0 ? theme.tealSoft : theme.surface.opacity(0.70),
                                        in: Capsule(style: .continuous)
                                    )
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            pinManager.toggleGroupVisibility(id: group.id)
                        } label: {
                            Image(systemName: group.isHidden ? "eye.slash" : "eye")
                                .font(.system(size: 11.5))
                                .foregroundStyle(group.isHidden ? theme.subtle : theme.muted)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            group.isHidden
                                ? L10n.pick(zh: "显示分组 \(displayName)", en: "Show group \(displayName)", languageOverride: lang)
                                : L10n.pick(zh: "隐藏分组 \(displayName)", en: "Hide group \(displayName)", languageOverride: lang)
                        )
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        isActive ? theme.selectedRow : theme.surfaceSubtle.opacity(theme.isDark ? 0.55 : 0.72),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isActive ? theme.teal.opacity(0.28) : Color.clear,
                                lineWidth: 0.75
                            )
                    )
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.glassFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(theme.glassRimGradient, lineWidth: 0.9)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(theme.line, lineWidth: 0.5)
        )
        .shadow(color: theme.glassShadow, radius: 8, x: 0, y: 2.5)
    }

    // MARK: - Translucent Footer Actions

    private var footerActionsSection: some View {
        VStack(spacing: 2) {
            PopoverActionRow(
                title: L10n.tr("menu.settings", languageOverride: lang),
                symbol: "gearshape.fill",
                shortcut: "⌘,",
                keyEquivalent: ",",
                keyModifiers: .command,
                theme: theme
            ) {
                closePopover()
                openSettings(.general)
            }

            PopoverActionRow(
                title: L10n.tr("menu.operation_guide", languageOverride: lang),
                symbol: "questionmark.circle.fill",
                shortcut: nil,
                theme: theme
            ) {
                closePopover()
                openOperationGuide()
            }

            PopoverActionRow(
                title: L10n.tr("menu.check_updates", languageOverride: lang),
                symbol: "arrow.down.circle.fill",
                shortcut: nil,
                theme: theme
            ) {
                let shouldTriggerCheck = !updateManager.state.isReadyToInstall && !updateManager.state.isBusy
                closePopover()
                openUpdateSettings(shouldTriggerCheck)
            }

            PopoverActionRow(
                title: L10n.tr("menu.quit", languageOverride: lang),
                symbol: "power",
                shortcut: "⌘Q",
                keyEquivalent: "q",
                keyModifiers: .command,
                theme: theme
            ) {
                closePopover()
                quitApp()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(theme.sidebarSurface.opacity(theme.isDark ? 0.35 : 0.42))
    }

    // MARK: - Helpers

    private func commitNewGroup() {
        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pinManager.createGroup(name: trimmed)
        newGroupName = ""
        isAddingGroup = false
    }

    private var popoverUpdatePillTitle: String? {
        switch updateManager.state {
        case .updateAvailable(let release):
            return L10n.format("update.status.available", languageOverride: lang, release.version.description)
        case .downloading(let release, let progress):
            if let pct = progress.percentInt {
                return "\(L10n.tr("update.status.downloading", languageOverride: lang)) v\(release.version) (\(pct)%)"
            }
            return "\(L10n.tr("update.status.downloading", languageOverride: lang)) v\(release.version)"
        case .verifying(let release):
            return L10n.format("update.status.verifying", languageOverride: lang, release.version.description)
        case .readyToInstall(let release, _, _):
            return "v\(release.version) · \(L10n.tr("update.status.ready", languageOverride: lang))"
        case .manualInstallRequired(let release, _, _):
            return L10n.pick(
                zh: "v\(release.version) 已下载 · 查看指引",
                en: "v\(release.version) Downloaded · View Guide",
                languageOverride: lang
            )
        case .installing(let release):
            return L10n.format("update.status.installing", languageOverride: lang, release.version.description)
        default:
            return nil
        }
    }

    private var popoverUpdatePillSymbol: String {
        switch updateManager.state {
        case .readyToInstall:
            return "checkmark.shield.fill"
        case .downloading, .verifying, .installing:
            return "arrow.down.circle.fill"
        default:
            return "sparkles"
        }
    }
}

// MARK: - iOS 27 Control Center Bento Glass Tiles

private struct BentoHeroGlassTile: View {
    let title: String
    let symbol: String
    let shortcut: String
    let gradient: LinearGradient
    let glowColor: Color
    let theme: VelaShotTheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 30, height: 30)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
                            )
                        Image(systemName: symbol)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                    }

                    Spacer(minLength: 4)

                    if !shortcut.isEmpty {
                        Text(shortcut)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.20), in: Capsule(style: .continuous))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6)
                            )
                    }
                }

                Spacer(minLength: 8)

                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .shadow(color: Color.black.opacity(0.16), radius: 2, x: 0, y: 1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 78, maxHeight: 78, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(gradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(isHovered ? 0.11 : 0.0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(theme.specularGlossBorder, lineWidth: 1.0)
            )
            .shadow(
                color: glowColor.opacity(isHovered ? 1.0 : 0.78),
                radius: isHovered ? 11 : 7,
                x: 0,
                y: isHovered ? 4 : 3
            )
            .scaleEffect(isHovered ? 1.012 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct BentoFrostedGlassTile: View {
    let title: String
    let symbol: String
    let shortcut: String
    let badgeForeground: Color
    let badgeBackground: Color
    let theme: VelaShotTheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    ZStack {
                        Circle()
                            .fill(badgeBackground)
                            .frame(width: 30, height: 30)
                            .overlay(
                                Circle()
                                    .strokeBorder(badgeForeground.opacity(0.22), lineWidth: 0.75)
                            )
                        Image(systemName: symbol)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(badgeForeground)
                    }

                    Spacer(minLength: 4)

                    if !shortcut.isEmpty {
                        Text(shortcut)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.muted)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(theme.surfaceSubtle, in: Capsule(style: .continuous))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(theme.panelBorder, lineWidth: 0.6)
                            )
                    }
                }

                Spacer(minLength: 8)

                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.inkStrong)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 74, maxHeight: 74, alignment: .leading)
            .background(
                isHovered ? theme.selectedRow : theme.glassFill,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(theme.glassRimGradient, lineWidth: 0.95)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isHovered ? theme.teal.opacity(0.32) : theme.line,
                        lineWidth: 0.65
                    )
            )
            .shadow(color: theme.glassShadow, radius: isHovered ? 9 : 6, x: 0, y: 2.5)
            .scaleEffect(isHovered ? 1.012 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Popover Row & Pill Components

private struct PopoverActionRow: View {
    let title: String
    let symbol: String
    let shortcut: String?
    var keyEquivalent: KeyEquivalent? = nil
    var keyModifiers: EventModifiers = []
    let theme: VelaShotTheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? theme.teal : theme.muted)
                    .frame(width: 17)
                Text(title)
                    .font(.system(size: 12.5, weight: isHovered ? .medium : .regular))
                    .foregroundStyle(isHovered ? theme.inkStrong : theme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                Spacer()
                if let shortcut, !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(isHovered ? theme.teal : theme.subtle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            isHovered ? theme.tealSoft : theme.surfaceSubtle.opacity(0.8),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 29)
            .background(
                isHovered ? theme.selectedRow.opacity(0.75) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .optionalKeyboardShortcut(keyEquivalent, modifiers: keyModifiers)
        .onHover { isHovered = $0 }
    }
}

private extension View {
    @ViewBuilder
    func optionalKeyboardShortcut(_ key: KeyEquivalent?, modifiers: EventModifiers) -> some View {
        if let key {
            self.keyboardShortcut(key, modifiers: modifiers)
        } else {
            self
        }
    }
}

private struct PopoverCompactPillButton: View {
    let title: String
    let symbol: String
    var disabled: Bool = false
    let theme: VelaShotTheme
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(disabled ? theme.subtle : (isHovered ? theme.teal : theme.inkStrong))
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                (isHovered && !disabled ? theme.selectedRow : theme.glassFill),
                in: Capsule(style: .continuous)
            )
            .background(.ultraThinMaterial, in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(theme.glassRimGradient, lineWidth: 0.85)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isHovered && !disabled ? theme.teal.opacity(0.32) : theme.line,
                        lineWidth: 0.65
                    )
            )
            .shadow(color: theme.glassShadow, radius: 4, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1.0)
        .onHover { isHovered = $0 }
    }
}
