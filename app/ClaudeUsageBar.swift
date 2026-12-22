import SwiftUI
import AppKit
import WebKit
import Carbon
import ServiceManagement

// Secondary text: system gray in dark; darker in light, where the vibrant
// ~50% gray over the white popover backing reads as washed out.
extension Color {
    static let secondaryText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .secondaryLabelColor
            : NSColor(white: 0.24, alpha: 1.0) // opaque: vibrancy washes out alpha grays
    })
}

/// Small square icon button with a hairline outline, for the popover header.
struct OutlinedIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(Color.secondaryText)
            .frame(width: 24, height: 22)
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(configuration.isPressed ? 0.2 : 0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// A banked limit reset the user can trigger (Claude grant or Codex reset credit).
struct ResetGrant: Equatable {
    let title: String
    let count: Int
    let expiresAt: Date?
}

/// Banked resets as a plain line: count on the left, expiry aligned right.
struct ResetRow: View {
    let title: String
    let detail: String?
    let help: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if let detail = detail {
                Text(detail)
            }
        }
        .font(.caption)
        .foregroundColor(Color.secondaryText)
        .help(help)
    }
}

// Where usage "should" sit right now, given how far into the reset window we
// are. Built by the view layer from a Pace; the two fields travel together so a
// tick can never be drawn without the tooltip explaining it.
struct PaceMarker {
    let expected: Double   // 0...1
    let tooltip: String
}

// Deterministic usage bar: the native linear ProgressView ignores .tint() in
// light (aqua) and vibrant rendering and falls back to accent blue.
struct UsageBar: View {
    let value: Double
    let color: Color
    var pace: PaceMarker? = nil

    @State private var isHovering = false

    private let tickWidth: CGFloat = 1.5

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(color)
                    .frame(width: max(0, min(1, value)) * geo.size.width)
                // Pace tick. Neutral rather than coloured so it stays legible over
                // both the saturated fill and the faint track, in either
                // appearance, without competing with the green/orange/red.
                if let pace = pace {
                    Rectangle()
                        .fill(Color.primary.opacity(0.7))
                        .frame(width: tickWidth)
                        .offset(x: max(0, min(1, pace.expected)) * geo.size.width - tickWidth / 2)
                }
            }
            // Trims a tick near either end against the rounded cap instead of
            // letting it poke out past the bar.
            .clipShape(Capsule())
            // Drawn after the clip so the bubble isn't trimmed to the capsule, and
            // anchored to the bar's leading edge rather than centred on the tick:
            // the popup is only 360pt wide, so a bubble that tracks the tick runs
            // off the right-hand side.
            .overlay(alignment: .topLeading) {
                if let pace = pace, isHovering {
                    PaceTooltip(text: pace.tooltip)
                        .offset(y: -24)
                }
            }
        }
        .frame(height: 6)
        // Hover, not .help(): the popover is never the key window (nothing calls
        // NSApp.activate) and AppKit tooltips don't fire in an inactive one — the
        // same reason PasteableNSTextView implements Cmd-V by hand. Tracked on the
        // whole bar, since a 1.5pt tick is nothing to aim at.
        .onHover { isHovering = $0 }
    }
}

// Tooltip bubble for the pace marker.
//
// Solid backing rather than a material: over the popover's own translucent
// backing a material reads as muddy. Sized to its text, which is safe because
// the string is bounded — at its longest, "Under pace: 100% used, 100% expected by now"
// still sits comfortably inside the bar.
struct PaceTooltip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(Color.primary)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .allowsHitTesting(false)
    }
}

// Main entry point
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var usageManager: UsageManager!
    var statusManager: StatusManager!
    var updateManager: UpdateManager!
    var eventMonitor: Any?
    var hotKeyRef: EventHotKeyRef?
    lazy var settingsWindowController = SettingsWindowController(usageManager: usageManager,
                                                                 statusManager: statusManager)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // NSUserNotification (deprecated but works without permissions for unsigned apps)
        NSLog("✅ App launched, notifications ready")

        // Create status bar item with variable length for compact display
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            // Create Claude logo as initial icon
            updateStatusIcon(session: 0, weekly: 0)
            button.action = #selector(handleClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self

            // Force the button to be visible
            button.appearsDisabled = false
            button.isEnabled = true
        }

        // Initialize managers
        usageManager = UsageManager(statusItem: statusItem, delegate: self)
        statusManager = StatusManager()
        // The rings' centre spark shows service status.
        statusManager.onEffectiveStatusChange = { [weak self] in self?.refreshStatusIcon() }
        updateManager = UpdateManager()

        // Create popover
        popover = NSPopover()
        // Initial guess; SwiftUI's intrinsic size (capped at 600) will drive the actual size.
        popover.contentSize = NSSize(width: 360, height: 320)
        popover.behavior = .transient
        let hostingController = NSHostingController(rootView: UsageView(
            usageManager: usageManager,
            statusManager: statusManager,
            updateManager: updateManager
        ))
        // Publish SwiftUI's size as preferredContentSize so the popover follows it.
        // Without this the popover stays at the initial contentSize above, and
        // taller content spills past its edges (off the top of the screen).
        if #available(macOS 13.0, *) {
            hostingController.sizingOptions = .preferredContentSize
        }
        popover.contentViewController = hostingController

        // Appearance preference: "system" (default) tracks the macOS light/dark
        // setting; "dark"/"light" force one (dark was hard-forced in v1.3.2 and
        // users complained about losing light mode). Applied after the popover
        // exists, and to the popover only: Settings follows macOS.
        applyAppearancePreference()

        // Re-apply when macOS flips light/dark, so a forced mode that matches
        // the system switches back to the native (inherited) rendering.
        DistributedNotificationCenter.default.addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            // The defaults key can lag the notification; re-resolve a tick later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self?.applyAppearancePreference()
            }
        }

        // Fetch initial data
        usageManager.fetchUsage()
        statusManager.fetch()
        updateManager.fetch()

        // Usage + Anthropic status are time-sensitive — poll every 5 min.
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            self.usageManager.fetchUsage()
            self.statusManager.fetch()
        }

        // App updates are infrequent (new release at most weekly) — poll every 3 hours.
        Timer.scheduledTimer(withTimeInterval: 3 * 3600, repeats: true) { _ in
            self.updateManager.fetch()
        }

        // Set up Cmd+U keyboard shortcut
        setupKeyboardShortcut()

        // Accessory apps never show a menu bar, but its key equivalents still
        // fire while the app is active — this gives the Settings window ⌘W.
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = appMenu
        let mainMenu = NSMenu()
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu
    }

    @objc func showSettings() {
        showSettings(tab: nil)
    }

    func showSettings(tab: SettingsTab?) {
        closePopover()
        settingsWindowController.show(tab: tab)
    }

    func applyAppearancePreference() {
        let mode = UserDefaults.standard.string(forKey: "appearance_mode") ?? "system"
        let systemIsDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        let isDark: Bool
        switch mode {
        case "dark":  isDark = true
        case "light": isDark = false
        default:      isDark = systemIsDark
        }
        // Always set an explicit, resolved appearance ("System" resolves to the
        // current macOS setting) so every mode uses the same rendering path:
        // inherited "vibrant" rendering drops ProgressView tints (bars turn
        // accent-blue) and shades colors slightly differently, which made
        // System and Dark look different. Set on the popover only, not
        // NSApp: the Settings window always follows the macOS setting.
        popover?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }

    func setupKeyboardShortcut() {
        // Check Accessibility permissions
        checkAccessibilityPermissions()

        // Only register if user has the shortcut enabled
        if usageManager.shortcutEnabled {
            registerGlobalHotKey()
        }
    }

    func setShortcutEnabled(_ enabled: Bool) {
        if enabled {
            registerGlobalHotKey()
        } else {
            unregisterGlobalHotKey()
        }
    }

    func checkAccessibilityPermissions() {
        // Check if app has Accessibility permissions
        let trusted = AXIsProcessTrusted()

        if !trusted {
            NSLog("⚠️ Accessibility permissions not granted")
            // Show alert to guide user
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let alert = NSAlert()
                alert.messageText = "Accessibility Permission Required"
                alert.informativeText = "ClaudeUsageBar needs Accessibility permission to use the Cmd+U keyboard shortcut.\n\nPlease enable it in:\nSystem Settings → Privacy & Security → Accessibility"
                alert.alertStyle = .informational
                alert.addButton(withTitle: "Open System Settings")
                alert.addButton(withTitle: "Skip for Now")

                let response = alert.runModal()
                if response == .alertFirstButtonReturn {
                    // Open System Settings
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }
            }
        } else {
            NSLog("✅ Accessibility permissions granted")
        }
    }

    func registerGlobalHotKey() {
        // Guard against double registration
        if hotKeyRef != nil { return }

        var hotKeyID = EventHotKeyID()
        // Use simple numeric ID instead of FourCharCode
        hotKeyID.signature = 0x436C5542 // 'ClUB' as hex
        hotKeyID.id = 1

        // Cmd+U key code
        let keyCode: UInt32 = 32 // 'U' key
        let modifiers: UInt32 = UInt32(cmdKey)

        // Create event spec for hotkey
        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = OSType(kEventHotKeyPressed)

        // Install event handler
        var handler: EventHandlerRef?
        let callback: EventHandlerUPP = { (nextHandler, event, userData) -> OSStatus in
            // Get the AppDelegate instance
            let appDelegate = Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue()

            // Toggle popover
            DispatchQueue.main.async {
                appDelegate.togglePopover()
            }

            return noErr
        }

        // Install the handler
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, selfPtr, &handler)

        // Register the hotkey
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)

        if status == noErr {
            NSLog("✅ Registered Cmd+U hotkey successfully")
        } else {
            NSLog("❌ Failed to register hotkey, status: \(status)")
        }
    }

    func unregisterGlobalHotKey() {
        if let hotKey = hotKeyRef {
            UnregisterEventHotKey(hotKey)
            hotKeyRef = nil
            NSLog("🗑️ Unregistered Cmd+U hotkey")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterGlobalHotKey()
    }

    @objc func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    @objc func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    @objc func handleClick() {
        guard let event = NSApp.currentEvent else { return }

        if event.type == .rightMouseUp {
            // Right click - show menu
            let menu = NSMenu()
            let toggleItem = NSMenuItem(title: "Toggle Usage (⌘U)", action: #selector(togglePopover), keyEquivalent: "u")
            toggleItem.keyEquivalentModifierMask = .command
            menu.addItem(toggleItem)
            menu.addItem(NSMenuItem(title: "Settings…", action: #selector(showSettings as () -> Void), keyEquivalent: ","))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(NSMenuItem(title: "Quit ClaudeUsageBar", action: #selector(quitApp), keyEquivalent: "q"))
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            // Left click - toggle popover
            togglePopover()
        }
    }

    func openPopover() {
        if let button = statusItem.button {
            // Force UI refresh by updating percentages
            DispatchQueue.main.async {
                self.usageManager.updatePercentages()
            }

            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

            // Add event monitor to detect clicks outside the popover
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if self?.popover.isShown == true {
                    self?.closePopover()
                }
            }
        }
    }

    func closePopover() {
        popover.performClose(nil)

        // Remove event monitor
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    /// `session` is nil on plans without a 5-hour limit; the text and spark
    /// then follow the weekly limit instead.
    func updateStatusIcon(session: Int?, weekly: Int) {
        guard let button = statusItem.button else { return }
        let options = IconOptions.current()
        let title = StatusIconRenderer.title(percent: session ?? weekly, options: options)
        // statusManager is created after the first call (at launch), hence the ?.
        let indicator = statusManager?.hasFetched == true ? statusManager?.effectiveIndicator : nil
        button.image = StatusIconRenderer.image(session: session, weekly: weekly,
                                                status: ServiceStatus(indicator: indicator),
                                                options: options)
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeft
    }

    /// Re-renders the status item from current usage, e.g. after an
    /// appearance setting changes.
    func refreshStatusIcon() {
        guard let usageManager = usageManager else { return }
        updateStatusIcon(session: usageManager.hasSession ? usageManager.sessionPercent : nil,
                         weekly: usageManager.weeklyPercent)
    }
}

// MARK: - Menu bar icon

/// Usage level shared by the spark and each ring: same 70/90 thresholds
/// the icon has always used.
enum IconLevel {
    case good, low, critical

    init(percent: Int) {
        if percent < 70 {
            self = .good
        } else if percent < 90 {
            self = .low
        } else {
            self = .critical
        }
    }

    /// Matches UsageView.colorForPercentage(_:), the popup's usage bars.
    var color: NSColor {
        switch self {
        case .good:     return .systemGreen
        case .low:      return .systemOrange
        case .critical: return .systemRed
        }
    }

    /// Monochrome spark size, relative to the colored spark. Without colour the
    /// level has to read from somewhere, so the spark shrinks as it runs out.
    var monochromeSparkScale: CGFloat {
        let full: CGFloat = 1.1
        switch self {
        case .good:     return full
        case .low:      return full * 0.8
        case .critical: return full * 0.6 * 0.9
        }
    }
}

enum IconStyle: String {
    case spark, rings
}

/// Claude service status for the rings' centre spark, from the same effective
/// (tracked-services) indicator as the popup's status dot.
enum ServiceStatus {
    case operational, minor, major, critical, unknown

    /// `indicator` is StatusManager.effectiveIndicator; nil before the first fetch.
    init(indicator: String?) {
        switch indicator {
        case "none":     self = .operational
        case "minor":    self = .minor
        case "major":    self = .major
        case "critical": self = .critical
        default:         self = .unknown
        }
    }

    /// Matches UsageView.statusColor(for:), the popup's dot, except that all-clear
    /// is the menu bar's own foreground: only problems should draw the eye.
    /// `darkBar` forces that foreground for the Settings preview, whose swatches
    /// mimic a menu bar other than the one the window draws in; nil resolves
    /// against the drawing appearance (the real menu bar).
    func color(darkBar: Bool? = nil) -> NSColor {
        switch self {
        case .operational:
            if let darkBar = darkBar { return darkBar ? .white : .black }
            return Self.menuBarForeground
        case .minor:       return .systemYellow
        case .major:       return .systemOrange
        case .critical:    return .systemRed
        case .unknown:     return .systemGray
        }
    }

    // Resolved while the image draws; the drawing handler re-runs when the
    // menu bar's appearance changes, so it follows like a template would.
    private static let menuBarForeground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black
    }

    /// Monochrome has no hue to spend, so the spark fades as service degrades.
    var monochromeOpacity: CGFloat {
        switch self {
        case .operational:   return 1.0
        case .minor, .major: return 0.5
        case .critical:      return 0.2
        case .unknown:       return 0
        }
    }
}

// Rings geometry. Developers can adjust it live from hidden "Tune Rings"
// sliders in Settings → Appearance, revealed by option-clicking the Appearance
// tab, or with:
//     defaults write com.claude.usagebar developer_tune_rings -bool YES
// Stored slider values always apply. Once they differ from the defaults the
// sliders stay visible, so a customized icon is never left with no visible
// way back; Reset returns to the defaults, after which Hide works.
struct IconTuning: Equatable {
    static let developerEnabledKey = "developer_tune_rings"
    static let ringRadiusKey = "tuning_ring_radius"
    static let ringStrokeKey = "tuning_ring_stroke"
    static let ringGapKey = "tuning_ring_gap"
    static let sparkWidthKey = "tuning_spark_width"

    static let defaultRingRadius: Double = 9.0    // outer edge of the outer ring; half the canvas
    static let defaultRingStroke: Double = 1.5
    static let defaultRingGap: Double = 1.0
    static let defaultSparkWidth: Double = 8.75   // points across the centre spark

    var ringRadius: Double = defaultRingRadius
    var ringStroke: Double = defaultRingStroke
    var ringGap: Double = defaultRingGap
    var sparkWidth: Double = defaultSparkWidth

    var isCustomized: Bool { self != IconTuning() }

    static func current(_ defaults: UserDefaults = .standard) -> IconTuning {
        IconTuning(
            ringRadius: defaults.object(forKey: ringRadiusKey) as? Double ?? defaultRingRadius,
            ringStroke: defaults.object(forKey: ringStrokeKey) as? Double ?? defaultRingStroke,
            ringGap: defaults.object(forKey: ringGapKey) as? Double ?? defaultRingGap,
            sparkWidth: defaults.object(forKey: sparkWidthKey) as? Double ?? defaultSparkWidth
        )
    }
}

/// Menu bar icon settings (Settings → Appearance).
struct IconOptions {
    static let showPercentageKey = "icon_show_percentage"
    static let monochromeKey = "icon_monochrome"
    static let styleKey = "icon_style"

    var showPercentage: Bool
    var monochrome: Bool
    var style: IconStyle
    var tuning = IconTuning()

    static func current(_ defaults: UserDefaults = .standard) -> IconOptions {
        IconOptions(
            // On unless switched off: an upgrade shouldn't hide the number.
            showPercentage: defaults.object(forKey: showPercentageKey) as? Bool ?? true,
            monochrome: defaults.bool(forKey: monochromeKey),
            style: IconStyle(rawValue: defaults.string(forKey: styleKey) ?? "") ?? .spark,
            tuning: IconTuning.current(defaults)
        )
    }
}

/// Draws the status item's icon and title. Pure, so the Appearance preview
/// renders exactly what the menu bar shows.
enum StatusIconRenderer {
    // Fixed canvas in every style and state, so the title never shifts when
    // the spark scales or the style changes.
    static let canvas = NSSize(width: 18, height: 18)

    static func title(percent: Int, options: IconOptions) -> String {
        options.showPercentage ? " \(max(0, min(100, percent)))%" : ""
    }

    /// `status` only affects the rings' centre spark. `darkBar` is for the
    /// Settings preview; see ServiceStatus.color(darkBar:).
    static func image(session: Int?, weekly: Int, status: ServiceStatus,
                      options: IconOptions, darkBar: Bool? = nil) -> NSImage {
        // Template images keep alpha, so the monochrome fade survives tinting.
        let sparkColor = options.monochrome
            ? NSColor.black.withAlphaComponent(status.monochromeOpacity)
            : status.color(darkBar: darkBar)
        // Ring tracks use the menu bar's foreground (black in monochrome, which
        // the template tint then resolves the same way).
        let trackColor = options.monochrome
            ? NSColor.black
            : ServiceStatus.operational.color(darkBar: darkBar)
        let image = NSImage(size: canvas, flipped: false) { rect in
            switch options.style {
            case .spark:
                drawSpark(in: rect, percent: session ?? weekly, monochrome: options.monochrome)
            case .rings:
                // Outside in: session, then weekly. Plans without a session
                // limit get the weekly ring alone, in the outer slot.
                let values = [session, weekly].compactMap { $0 }
                drawRings(in: rect, percents: values, monochrome: options.monochrome,
                          trackColor: trackColor,
                          radius: CGFloat(options.tuning.ringRadius),
                          lineWidth: CGFloat(options.tuning.ringStroke),
                          gap: CGFloat(options.tuning.ringGap))
                // Small spark in the middle, a fixed size: the rings carry
                // usage, so the spark carries Claude's service status. Width 0
                // means no spark.
                if options.tuning.sparkWidth > 0 {
                    drawSpark(in: rect, percent: session ?? weekly, monochrome: options.monochrome,
                              scale: CGFloat(options.tuning.sparkWidth) / sparkDesignWidth,
                              color: sparkColor)
                }
            }
            return true
        }
        // Template images are tinted by the menu bar (white on dark, black on
        // light), so monochrome stays legible over any wallpaper.
        image.isTemplate = options.monochrome
        return image
    }

    /// Width of the spark design's points (x 1...15) at scale 1.
    private static let sparkDesignWidth: CGFloat = 14

    /// `scale` overrides the level-based size, relative to the 16pt design;
    /// `color` overrides the level color (or black, in monochrome).
    private static func drawSpark(in rect: NSRect, percent: Int, monochrome: Bool,
                                  scale fixedScale: CGFloat? = nil, color fixedColor: NSColor? = nil) {
        let level = IconLevel(percent: percent)

        // 16pt design from the original SVG:
        // M8 1L9 6L13 3L10 7L15 8L10 9L13 13L9 10L8 15L7 10L3 13L6 9L1 8L6 7L3 3L7 6L8 1Z
        let points: [(CGFloat, CGFloat)] = [
            (8, 1), (9, 6), (13, 3), (10, 7), (15, 8), (10, 9), (13, 13), (9, 10),
            (8, 15), (7, 10), (3, 13), (6, 9), (1, 8), (6, 7), (3, 3), (7, 6)
        ]
        // Centre the 16pt design on the canvas, scaled about its middle.
        let scale = fixedScale ?? (monochrome ? level.monochromeSparkScale : 1.0)
        func place(_ point: (CGFloat, CGFloat)) -> NSPoint {
            NSPoint(x: rect.midX + (point.0 - 8) * scale, y: rect.midY + (point.1 - 8) * scale)
        }
        let path = NSBezierPath()
        path.move(to: place(points[0]))
        for point in points.dropFirst() {
            path.line(to: place(point))
        }
        path.close()

        (fixedColor ?? (monochrome ? NSColor.black : level.color)).setFill()
        path.fill()
    }

    /// `outerRadius` is the outer ring's outer edge, capped at the canvas edge.
    private static func drawRings(in rect: NSRect, percents: [Int], monochrome: Bool,
                                  trackColor: NSColor,
                                  radius outerRadius: CGFloat, lineWidth: CGFloat, gap: CGFloat) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        var radius = min(outerRadius, min(rect.width, rect.height) / 2) - lineWidth / 2

        for percent in percents {
            let color = monochrome ? NSColor.black : IconLevel(percent: percent).color

            // 30% track behind the ring, in the menu bar's foreground.
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = lineWidth
            trackColor.withAlphaComponent(0.3).setStroke()
            track.stroke()

            // Fill clockwise from 12 o'clock, like the Fitness rings.
            let fraction = CGFloat(max(0, min(100, percent))) / 100
            if fraction > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius,
                              startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }

            radius -= lineWidth + gap
        }
    }
}

// NSColor extension for hex conversion
extension NSColor {
    var hexString: String {
        guard let rgbColor = self.usingColorSpace(.deviceRGB) else {
            return "#000000"
        }
        let r = Int(rgbColor.redComponent * 255)
        let g = Int(rgbColor.greenComponent * 255)
        let b = Int(rgbColor.blueComponent * 255)
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// Main entry point
@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

class UsageManager: ObservableObject {
    @Published var sessionUsage: Int = 0
    // False when the plan has no 5-hour limit (`five_hour: null`, e.g. Max 20x).
    @Published var hasSession: Bool = false
    @Published var sessionLimit: Int = 100
    @Published var weeklyUsage: Int = 0
    @Published var weeklyLimit: Int = 100
    @Published var weeklySonnetUsage: Int = 0
    @Published var weeklySonnetLimit: Int = 100
    @Published var weeklyFableUsage: Int = 0
    @Published var weeklyFableLimit: Int = 100
    // Extra usage spend (from /overage_spend_limit). Shown only when there's spend.
    @Published var extraSpentMinor: Int = 0
    @Published var extraLimitMinor: Int = 0
    @Published var extraResetsAt: Date?
    @Published var freeCreditsMinor: Int = 0   // remaining free/promo credits (/prepaid/credits)
    // Banked usage-limit resets the user can trigger on claude.ai (e.g. the Opus 5.5
    // launch grant). Read-only here: using one is a POST on /reset_rate_limits.
    @Published var limitResetsLeft: Int = 0
    @Published var limitResetGrants: [ResetGrant] = []
    @Published var creditCurrency: String = "USD"
    @Published var hasCreditUsage: Bool = false
    // Dollar allowance claude.ai calls `iguana_necktie` (e.g. $250, renews monthly).
    // nil when the account doesn't have it: the row is hidden entirely.
    @Published var sessionCreditsUsed: Double = 0
    @Published var sessionCreditsLimit: Double = 0
    @Published var sessionCreditsResetsAt: Date?
    @Published var sessionResetsAt: Date?
    @Published var weeklyResetsAt: Date?
    @Published var weeklySonnetResetsAt: Date?
    @Published var weeklyFableResetsAt: Date?
    @Published var lastUpdated: Date = Date()
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var usageNotificationsEnabled: Bool = true
    @Published var statusNotificationsEnabled: Bool = true
    @Published var openAtLogin: Bool = false
    @Published var hasWeeklySonnet: Bool = false
    @Published var hasWeeklyFable: Bool = false
    @Published var hasFetchedData: Bool = false
    @Published var isAccessibilityEnabled: Bool = false
    @Published var shortcutEnabled: Bool = true
    @Published var paceMarkerEnabled: Bool = false

    private var statusItem: NSStatusItem?
    private var sessionCookie: String = ""
    private weak var delegate: AppDelegate?
    private var lastNotifiedThreshold: Int = 0

    init(statusItem: NSStatusItem?, delegate: AppDelegate? = nil) {
        self.statusItem = statusItem
        self.delegate = delegate
        loadSessionCookie()
        loadSettings()
        checkAccessibilityStatus()
    }

    func checkAccessibilityStatus() {
        isAccessibilityEnabled = AXIsProcessTrusted()
    }

    func loadSessionCookie() {
        if let savedCookie = UserDefaults.standard.string(forKey: "claude_session_cookie") {
            sessionCookie = savedCookie
        }
    }

    func loadSettings() {
        // Migrate from legacy single notifications_enabled flag (pre-v1.1) to split flags
        let hasUsageKey  = UserDefaults.standard.object(forKey: "usage_notifications_enabled")  != nil
        let hasStatusKey = UserDefaults.standard.object(forKey: "status_notifications_enabled") != nil

        if !hasUsageKey || !hasStatusKey {
            let legacyHasKey = UserDefaults.standard.object(forKey: "notifications_enabled") != nil
            let legacyValue  = legacyHasKey ? UserDefaults.standard.bool(forKey: "notifications_enabled") : true
            if !hasUsageKey {
                usageNotificationsEnabled = legacyValue
                UserDefaults.standard.set(legacyValue, forKey: "usage_notifications_enabled")
            }
            if !hasStatusKey {
                statusNotificationsEnabled = legacyValue
                UserDefaults.standard.set(legacyValue, forKey: "status_notifications_enabled")
            }
        }
        if hasUsageKey {
            usageNotificationsEnabled = UserDefaults.standard.bool(forKey: "usage_notifications_enabled")
        }
        if hasStatusKey {
            statusNotificationsEnabled = UserDefaults.standard.bool(forKey: "status_notifications_enabled")
        }

        // Reflect the real system login-item state, not just a stored bool.
        if #available(macOS 13.0, *) {
            openAtLogin = (SMAppService.mainApp.status == .enabled)
        } else {
            openAtLogin = UserDefaults.standard.bool(forKey: "open_at_login")
        }
        lastNotifiedThreshold = UserDefaults.standard.integer(forKey: "last_notified_threshold")
        // Default shortcut to enabled if not previously set
        if UserDefaults.standard.object(forKey: "shortcut_enabled") == nil {
            shortcutEnabled = true
        } else {
            shortcutEnabled = UserDefaults.standard.bool(forKey: "shortcut_enabled")
        }
        // Off unless switched on: an upgrade shouldn't change how the bars look
        // without being asked. bool(forKey:) already returns false when unset.
        paceMarkerEnabled = UserDefaults.standard.bool(forKey: "pace_marker_enabled")
    }

    func saveSettings() {
        UserDefaults.standard.set(usageNotificationsEnabled,  forKey: "usage_notifications_enabled")
        UserDefaults.standard.set(statusNotificationsEnabled, forKey: "status_notifications_enabled")
        UserDefaults.standard.set(openAtLogin, forKey: "open_at_login")
        UserDefaults.standard.set(shortcutEnabled, forKey: "shortcut_enabled")
        UserDefaults.standard.set(paceMarkerEnabled, forKey: "pace_marker_enabled")
        UserDefaults.standard.synchronize()
    }

    // Actually register/unregister the app as a macOS login item.
    func applyLoginItem(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            NSLog("🔑 Login item \(enabled ? "registered" : "unregistered")")
        } catch {
            NSLog("❌ Login item error: \(error.localizedDescription)")
        }
    }

    func saveSessionCookie(_ cookie: String) {
        NSLog("ClaudeUsage: Saving cookie, length: \(cookie.count)")
        sessionCookie = cookie
        UserDefaults.standard.set(cookie, forKey: "claude_session_cookie")
        UserDefaults.standard.synchronize()
        NSLog("ClaudeUsage: Cookie saved successfully")
    }

    func clearSessionCookie() {
        NSLog("ClaudeUsage: Clearing cookie")
        sessionCookie = ""
        UserDefaults.standard.removeObject(forKey: "claude_session_cookie")
        UserDefaults.standard.synchronize()

        // Reset all data
        sessionUsage = 0
        weeklyUsage = 0
        weeklySonnetUsage = 0
        weeklyFableUsage = 0
        sessionResetsAt = nil
        weeklyResetsAt = nil
        weeklySonnetResetsAt = nil
        weeklyFableResetsAt = nil
        extraSpentMinor = 0
        extraLimitMinor = 0
        extraResetsAt = nil
        freeCreditsMinor = 0
        limitResetsLeft = 0
        limitResetGrants = []
        sessionCreditsLimit = 0
        sessionCreditsUsed = 0
        sessionCreditsResetsAt = nil
        hasCreditUsage = false
        hasFetchedData = false
        hasWeeklySonnet = false
        hasWeeklyFable = false
        errorMessage = nil
        lastNotifiedThreshold = 0
        UserDefaults.standard.set(0, forKey: "last_notified_threshold")

        // Update status bar to show 0%
        delegate?.updateStatusIcon(session: 0, weekly: 0)

        NSLog("ClaudeUsage: Cookie cleared, data reset")
    }

    func fetchOrganizationId(completion: @escaping (String?) -> Void) {
        // Get org ID from the lastActiveOrg cookie value
        let cookieParts = sessionCookie.components(separatedBy: ";")
        for part in cookieParts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("lastActiveOrg=") {
                let orgId = trimmed.replacingOccurrences(of: "lastActiveOrg=", with: "")
                NSLog("📋 Found org ID in cookie: \(orgId)")
                completion(orgId)
                return
            }
        }

        // If not in cookie, fetch from bootstrap
        guard let url = URL(string: "https://claude.ai/api/bootstrap") else {
            completion(nil)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("sessionKey=\(sessionCookie)", forHTTPHeaderField: "Cookie")

        NSLog("📡 Fetching bootstrap to get org ID...")

        URLSession.shared.dataTask(with: request) { data, response, error in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let account = json["account"] as? [String: Any],
                  let lastActiveOrgId = account["lastActiveOrgId"] as? String else {
                NSLog("❌ Could not parse org ID from bootstrap")
                completion(nil)
                return
            }
            NSLog("✅ Got org ID from bootstrap: \(lastActiveOrgId)")
            completion(lastActiveOrgId)
        }.resume()
    }

    func fetchUsage() {
        guard !sessionCookie.isEmpty else {
            DispatchQueue.main.async {
                self.errorMessage = "Session cookie not set"
                self.updateStatusBar()
            }
            return
        }

        isLoading = true
        errorMessage = nil

        // Extract org ID from cookie
        fetchOrganizationId { [weak self] orgId in
            guard let self = self, let orgId = orgId else {
                DispatchQueue.main.async {
                    self?.errorMessage = "Could not get org ID from cookie"
                    self?.isLoading = false
                }
                return
            }

            self.fetchUsageWithOrgId(orgId)
            self.fetchExtraUsage(orgId)
            self.fetchFreeCredits(orgId)
            self.fetchLimitResets(orgId)
        }
    }

    // Usage-limit resets the account can still use. claude.ai's Settings > Usage reads
    // the same `cedar_ember` object from /usage with `cedar_ember=1`; we only GET it.
    func fetchLimitResets(_ orgId: String) {
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgId)/usage?cedar_ember=1&skip_spend=1") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("claude.ai", forHTTPHeaderField: "authority")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                let grants = Self.parseLimitResets(json["cedar_ember"])
                self.limitResetGrants = grants
                self.limitResetsLeft = grants.reduce(0) { $0 + $1.count }
                NSLog("🔄 Limit resets available: \(self.limitResetsLeft)")
            }
        }.resume()
    }

    /// Grants with resets still usable (not paused, inside their window).
    static func parseLimitResets(_ raw: Any?, now: Date = Date()) -> [ResetGrant] {
        guard let obj = raw as? [String: Any],
              (obj["eligible"] as? Bool) == true,
              let grants = obj["grants"] as? [[String: Any]] else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()
        func date(_ v: Any?) -> Date? {
            guard let s = v as? String else { return nil }
            return iso.date(from: s) ?? isoNoFrac.date(from: s)
        }
        var out: [ResetGrant] = []
        for g in grants {
            let left = (g["resets_left"] as? Int) ?? 0
            guard left > 0, (g["paused"] as? Bool) != true,
                  let end = date(g["ends_at"]), end > now else { continue }
            if let start = date(g["starts_at"]), start > now { continue }
            out.append(ResetGrant(title: (g["label"] as? String) ?? "Usage-limit reset", count: left, expiresAt: end))
        }
        return out
    }

    // Remaining free/promo credits (balance) from /prepaid/credits.
    func fetchFreeCredits(_ orgId: String) {
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgId)/prepaid/credits") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("claude.ai", forHTTPHeaderField: "authority")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                // `amount` is the current balance; fall back to summing remaining tranches.
                if let amount = json["amount"] as? Int {
                    self.freeCreditsMinor = amount
                } else {
                    var remaining = 0
                    for key in ["tranches", "promo_tranches"] {
                        if let arr = json[key] as? [[String: Any]] {
                            for t in arr { remaining += (t["remaining_amount_minor_units"] as? Int) ?? 0 }
                        }
                    }
                    self.freeCreditsMinor = remaining
                }
                if let cur = json["currency"] as? String { self.creditCurrency = cur }
                NSLog("🎁 Free credits left: \(self.freeCreditsMinor) \(self.creditCurrency)")
            }
        }.resume()
    }

    // Extra usage spend + monthly limit live on a separate endpoint (not /usage).
    func fetchExtraUsage(_ orgId: String) {
        guard let url = URL(string: "https://claude.ai/api/organizations/\(orgId)/overage_spend_limit") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("claude.ai", forHTTPHeaderField: "authority")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

                let spent = (json["used_credits"] as? Int) ?? 0
                let limit = (json["monthly_credit_limit"] as? Int) ?? 0
                self.extraSpentMinor = spent
                self.extraLimitMinor = limit
                self.creditCurrency = (json["currency"] as? String) ?? "USD"
                if let resetStr = json["disabled_until"] as? String {
                    let f = ISO8601DateFormatter()
                    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    self.extraResetsAt = f.date(from: resetStr) ?? ISO8601DateFormatter().date(from: resetStr)
                }
                self.hasCreditUsage = spent > 0
                NSLog("💳 Extra usage: \(spent)/\(limit) \(self.creditCurrency)")
            }
        }.resume()
    }

    func fetchUsageWithOrgId(_ orgId: String) {
        let urlString = "https://claude.ai/api/organizations/\(orgId)/usage"

        guard let url = URL(string: urlString) else {
            DispatchQueue.main.async {
                self.errorMessage = "Invalid URL"
                self.isLoading = false
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        // Use the full cookie string (user provides all cookies, not just sessionKey)
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("claude.ai", forHTTPHeaderField: "authority")

        NSLog("🔍 Fetching from: \(urlString)")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                self?.isLoading = false

                if let error = error {
                    NSLog("❌ Error: \(error.localizedDescription)")
                    self?.errorMessage = "Network error"
                    self?.updateStatusBar()
                    return
                }

                guard let httpResponse = response as? HTTPURLResponse else {
                    self?.errorMessage = "Invalid response"
                    self?.updateStatusBar()
                    return
                }

                NSLog("📡 Status: \(httpResponse.statusCode)")

                if let data = data, let responseString = String(data: data, encoding: .utf8) {
                    NSLog("📦 Response: \(responseString)")
                }

                if httpResponse.statusCode == 200, let data = data {
                    self?.parseUsageData(data)
                } else {
                    self?.errorMessage = "HTTP \(httpResponse.statusCode)"
                }

                self?.updateStatusBar()
            }
        }.resume()
    }

    func parseUsageData(_ data: Data) {
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                errorMessage = "Invalid JSON"
                return
            }

            NSLog("📊 Parsing usage data...")

            let iso8601Formatter = ISO8601DateFormatter()
            iso8601Formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            // The API drops the fraction when it is zero ("2026-12-27T08:00:00+00:00"),
            // which the fractional formatter rejects. Accept both forms.
            let iso8601NoFraction = ISO8601DateFormatter()
            func parseDate(_ s: String) -> Date? {
                iso8601Formatter.date(from: s) ?? iso8601NoFraction.date(from: s)
            }

            // Parse the actual claude.ai response format
            if let fiveHour = json["five_hour"] as? [String: Any] {
                hasSession = true
                if let sessionUtil = fiveHour["utilization"] as? Double {
                    sessionUsage = Int(sessionUtil)
                    sessionLimit = 100
                }
                if let resetsAtString = fiveHour["resets_at"] as? String {
                    NSLog("🕐 Session resets_at string: \(resetsAtString)")
                    if let resetsAt = parseDate(resetsAtString) {
                        sessionResetsAt = resetsAt
                        NSLog("✅ Parsed session reset time: \(resetsAt)")
                    } else {
                        sessionResetsAt = nil
                        NSLog("❌ Failed to parse session reset time")
                    }
                } else {
                    sessionResetsAt = nil   // never keep a past window's date
                }
            } else {
                // No 5-hour limit on this plan. Re-checked on every fetch, so the
                // session comes back on its own if the plan gets one again.
                hasSession = false
                sessionUsage = 0
                sessionResetsAt = nil
            }

            if let credits = json["iguana_necktie"] as? [String: Any],
               let limit = (credits["limit_dollars"] as? NSNumber)?.doubleValue, limit > 0 {
                sessionCreditsLimit = limit
                sessionCreditsUsed = (credits["used_dollars"] as? NSNumber)?.doubleValue ?? 0
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let resets = credits["resets_at"] as? String
                sessionCreditsResetsAt = resets.flatMap { f.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
            } else {
                sessionCreditsLimit = 0
                sessionCreditsUsed = 0
                sessionCreditsResetsAt = nil
            }

            if let sevenDay = json["seven_day"] as? [String: Any] {
                if let weeklyUtil = sevenDay["utilization"] as? Double {
                    weeklyUsage = Int(weeklyUtil)
                    weeklyLimit = 100
                }
                if let resetsAtString = sevenDay["resets_at"] as? String {
                    NSLog("🕐 Weekly resets_at string: \(resetsAtString)")
                    if let resetsAt = parseDate(resetsAtString) {
                        weeklyResetsAt = resetsAt
                        NSLog("✅ Parsed weekly reset time: \(resetsAt)")
                    } else {
                        weeklyResetsAt = nil
                        NSLog("❌ Failed to parse weekly reset time")
                    }
                } else {
                    weeklyResetsAt = nil   // never keep a past window's date
                }
            }

            // Check for seven_day_sonnet (Pro plan feature)
            if let sevenDaySonnet = json["seven_day_sonnet"] as? [String: Any] {
                hasWeeklySonnet = true
                if let sonnetUtil = sevenDaySonnet["utilization"] as? Double {
                    weeklySonnetUsage = Int(sonnetUtil)
                    weeklySonnetLimit = 100
                }
                if let resetsAtString = sevenDaySonnet["resets_at"] as? String {
                    NSLog("🕐 Weekly Sonnet resets_at string: \(resetsAtString)")
                    if let resetsAt = parseDate(resetsAtString) {
                        weeklySonnetResetsAt = resetsAt
                        NSLog("✅ Parsed weekly Sonnet reset time: \(resetsAt)")
                    } else {
                        weeklySonnetResetsAt = nil
                        NSLog("❌ Failed to parse weekly Sonnet reset time")
                    }
                } else {
                    weeklySonnetResetsAt = nil   // never keep a past window's date
                }
            } else {
                hasWeeklySonnet = false
            }

            // Fable is a new, separately-counted model. It isn't a top-level
            // key like seven_day_sonnet — it lives in the `limits` array as a
            // model-scoped weekly limit (scope.model.display_name == "Fable").
            // The bar is only surfaced in the UI when usage is above 1%.
            hasWeeklyFable = false
            if let limits = json["limits"] as? [[String: Any]] {
                let fableLimit = limits.first { entry in
                    let scope = entry["scope"] as? [String: Any]
                    let model = scope?["model"] as? [String: Any]
                    return (model?["display_name"] as? String) == "Fable"
                }
                if let fable = fableLimit {
                    hasWeeklyFable = true
                    // `percent` may decode as Int or Double depending on payload.
                    if let p = fable["percent"] as? Int {
                        weeklyFableUsage = p
                    } else if let p = fable["percent"] as? Double {
                        weeklyFableUsage = Int(p)
                    }
                    weeklyFableLimit = 100
                    if let resetsAtString = fable["resets_at"] as? String {
                        NSLog("🕐 Weekly Fable resets_at string: \(resetsAtString)")
                        if let resetsAt = parseDate(resetsAtString) {
                            weeklyFableResetsAt = resetsAt
                            NSLog("✅ Parsed weekly Fable reset time: \(resetsAt)")
                        } else {
                            weeklyFableResetsAt = nil
                            NSLog("❌ Failed to parse weekly Fable reset time")
                        }
                    } else {
                        weeklyFableResetsAt = nil   // never keep a past window's date
                    }
                }
            }

            // (Prepaid usage credits are fetched separately from /prepaid/credits.)

            // Log what we found
            NSLog("✅ Parsed: Session \(sessionUsage)%, Weekly \(weeklyUsage)%\(hasWeeklySonnet ? ", Weekly Sonnet \(weeklySonnetUsage)%" : "")\(hasWeeklyFable ? ", Weekly Fable \(weeklyFableUsage)%" : "")")

            lastUpdated = Date()
            errorMessage = nil
            hasFetchedData = true

            // Update percentage values for progress bars
            updatePercentages()
        } catch {
            NSLog("❌ Parse error: \(error.localizedDescription)")
            errorMessage = "Parse error"
        }
    }

    var sessionPercent: Int { Int((Double(sessionUsage) / Double(sessionLimit)) * 100) }
    var weeklyPercent: Int { Int((Double(weeklyUsage) / Double(weeklyLimit)) * 100) }

    func updateStatusBar() {
        // Plans without a 5-hour limit follow the weekly limit instead.
        let percent = hasSession ? sessionPercent : weeklyPercent

        // Update the icon
        delegate?.updateStatusIcon(session: hasSession ? sessionPercent : nil, weekly: weeklyPercent)

        // Check for notification thresholds
        checkNotificationThresholds(percentage: percent)
    }

    func checkNotificationThresholds(percentage: Int) {
        NSLog("🔔 Checking notifications: percentage=\(percentage)%, enabled=\(usageNotificationsEnabled), lastNotified=\(lastNotifiedThreshold)%")

        guard usageNotificationsEnabled else {
            NSLog("⚠️ Usage notifications disabled")
            return
        }

        let thresholds = [25, 50, 75, 90]

        for threshold in thresholds {
            if percentage >= threshold && lastNotifiedThreshold < threshold {
                NSLog("📬 Sending notification for \(threshold)% threshold")
                sendNotification(percentage: percentage, threshold: threshold)
                lastNotifiedThreshold = threshold
                // Persist the threshold
                UserDefaults.standard.set(lastNotifiedThreshold, forKey: "last_notified_threshold")
                UserDefaults.standard.synchronize()
            }
        }

        // Reset if usage drops below current threshold
        if percentage < lastNotifiedThreshold {
            let newThreshold = thresholds.filter { $0 <= percentage }.last ?? 0
            NSLog("🔄 Resetting notification threshold from \(lastNotifiedThreshold)% to \(newThreshold)%")
            lastNotifiedThreshold = newThreshold
            UserDefaults.standard.set(lastNotifiedThreshold, forKey: "last_notified_threshold")
            UserDefaults.standard.synchronize()
        }
    }

    func sendNotification(percentage: Int, threshold: Int) {
        let notification = NSUserNotification()
        notification.title = "Claude Usage Alert"
        notification.informativeText = "You've reached \(percentage)% of your \(hasSession ? "5-hour session" : "weekly") limit"
        notification.soundName = NSUserNotificationDefaultSoundName

        NSUserNotificationCenter.default.deliver(notification)
        NSLog("📬 Sent notification for \(threshold)% threshold")
    }

    func sendTestNotification() {
        NSLog("🔔 Test notification button clicked")

        let notification = NSUserNotification()
        notification.title = "Claude Usage Alert"
        notification.informativeText = "Test notification - You've reached 75% of your 5-hour session limit"
        notification.soundName = NSUserNotificationDefaultSoundName

        NSUserNotificationCenter.default.deliver(notification)
        NSLog("📬 Test notification sent successfully")
    }

    @Published var sessionPercentage: Double = 0.0
    @Published var weeklyPercentage: Double = 0.0
    @Published var weeklySonnetPercentage: Double = 0.0
    @Published var weeklyFablePercentage: Double = 0.0

    func updatePercentages() {
        sessionPercentage = Double(sessionUsage) / Double(sessionLimit)
        weeklyPercentage = Double(weeklyUsage) / Double(weeklyLimit)
        weeklySonnetPercentage = Double(weeklySonnetUsage) / Double(weeklySonnetLimit)
        weeklyFablePercentage = Double(weeklyFableUsage) / Double(weeklyFableLimit)
    }
}

// MARK: - Pace

// Fixed window lengths per limit type. Flat seconds, not calendar units:
// resets_at is an absolute server timestamp, so subtracting 7*24h stays correct
// across a DST boundary where a calendar "7 days" would land an hour off.
enum PaceWindow {
    static let session: TimeInterval = 5 * 3600
    static let weekly: TimeInterval = 7 * 24 * 3600
}

struct Pace {
    let expected: Double      // 0...1 — where the fill "should" be by now
    let elapsed: TimeInterval

    // The API reports only resets_at, never the window start — but since the
    // window length is fixed by limit type, the start is derived exactly rather
    // than estimated.
    //
    // Fails whenever there's nothing honest to draw: no data yet, the reset is
    // already due (stale fetch — a marker pinned at 100% would assert something
    // false), or the clock sits before the window even opened.
    init?(resetsAt: Date?, window: TimeInterval, now: Date = Date()) {
        guard let resetsAt = resetsAt, window > 0, now < resetsAt else { return nil }
        let elapsed = now.timeIntervalSince(resetsAt.addingTimeInterval(-window))
        guard elapsed >= 0 else { return nil }
        self.expected = min(1, max(0, elapsed / window))
        self.elapsed = elapsed
    }
}

// MARK: - Anthropic Service Status

struct StatusIncident: Identifiable, Equatable {
    let id: String
    let name: String
    let status: String           // investigating | identified | monitoring | resolved
    let latestUpdate: String
    let updatedAt: Date?
    let componentIds: [String]
}

struct AffectedComponent: Identifiable, Equatable {
    let id: String
    let name: String
    let status: String           // degraded_performance | partial_outage | major_outage
}

struct StatusComponent: Identifiable, Equatable {
    let id: String
    let name: String
    let status: String           // operational | degraded_performance | ...
}

private let defaultTrackedComponents: [StatusComponent] = [
    StatusComponent(id: "c-claude-ai",      name: "claude.ai",                          status: "operational"),
    StatusComponent(id: "c-claude-console", name: "Claude Console (platform.claude.com)", status: "operational"),
    StatusComponent(id: "c-claude-api",     name: "Claude API (api.anthropic.com)",     status: "operational"),
    StatusComponent(id: "c-claude-code",    name: "Claude Code",                         status: "operational"),
    StatusComponent(id: "c-claude-cowork",  name: "Claude Cowork",                       status: "operational"),
    StatusComponent(id: "c-claude-gov",     name: "Claude for Government",              status: "operational"),
]

private let defaultTrackedComponentIdSet: Set<String> = Set(
    defaultTrackedComponents.map { $0.id }.filter { $0 != "c-claude-gov" }
)

class StatusManager: ObservableObject {
    @Published var indicator: String = "none"        // none | minor | major | critical (raw, global)
    @Published var statusDescription: String = "All systems operational"
    @Published var incidents: [StatusIncident] = []
    @Published var affectedComponents: [AffectedComponent] = []
    @Published var allComponents: [StatusComponent] = defaultTrackedComponents
    @Published var selectedComponentIds: Set<String> = defaultTrackedComponentIdSet
    @Published var lastUpdated: Date?
    @Published var hasFetched: Bool = false
    /// Called on the main queue after a fetch or a tracked-services change.
    var onEffectiveStatusChange: (() -> Void)?

    // Canonical URL (status.anthropic.com 302-redirects here)
    private let endpoint = URL(string: "https://status.claude.com/api/v2/summary.json")!

    init() {
        if let saved = UserDefaults.standard.array(forKey: "tracked_component_ids") as? [String] {
            selectedComponentIds = Set(saved)
        }
        // Clean up legacy debug pref if present
        UserDefaults.standard.removeObject(forKey: "status_preview_mode")
    }

    func toggleComponent(_ id: String) {
        if selectedComponentIds.contains(id) {
            selectedComponentIds.remove(id)
        } else {
            selectedComponentIds.insert(id)
        }
        UserDefaults.standard.set(Array(selectedComponentIds), forKey: "tracked_component_ids")
        onEffectiveStatusChange?()
    }

    func isTracked(_ id: String) -> Bool {
        selectedComponentIds.contains(id)
    }

    // MARK: - Filtered/effective views (respect tracked components)

    var filteredAffectedComponents: [AffectedComponent] {
        affectedComponents.filter { selectedComponentIds.contains($0.id) }
    }

    var filteredIncidents: [StatusIncident] {
        incidents.filter { incident in
            guard !incident.componentIds.isEmpty else { return true }
            return incident.componentIds.contains(where: { selectedComponentIds.contains($0) })
        }
    }

    var effectiveIndicator: String {
        let trackedComponents = allComponents.filter { selectedComponentIds.contains($0.id) }
        let max = trackedComponents.map { severity(for: $0.status) }.max() ?? 0
        switch max {
        case 0:  return "none"
        case 1:  return "minor"
        case 2:  return "major"
        default: return "critical"
        }
    }

    private func severity(for componentStatus: String) -> Int {
        switch componentStatus {
        case "operational":          return 0
        case "under_maintenance":    return 1
        case "degraded_performance": return 1
        case "partial_outage":       return 2
        case "major_outage":         return 3
        default:                     return 0
        }
    }

    func fetch() {
        let request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self = self, let data = data else { return }
            self.parse(data)
        }.resume()
    }

    private func parse(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = json["status"] as? [String: Any],
              let indicator = status["indicator"] as? String,
              let desc = status["description"] as? String else {
            return
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()
        isoNoFrac.formatOptions = [.withInternetDateTime]

        var parsedIncidents: [StatusIncident] = []
        if let raw = json["incidents"] as? [[String: Any]] {
            for inc in raw {
                guard let id = inc["id"] as? String,
                      let name = inc["name"] as? String,
                      let st = inc["status"] as? String else { continue }
                if st == "resolved" || st == "postmortem" { continue }
                let updates = inc["incident_updates"] as? [[String: Any]] ?? []
                let latest = (updates.first?["body"] as? String) ?? ""
                let dateStr = (updates.first?["created_at"] as? String) ?? (inc["updated_at"] as? String)
                let updatedAt = dateStr.flatMap { iso.date(from: $0) ?? isoNoFrac.date(from: $0) }
                let compIds = (inc["components"] as? [[String: Any]] ?? [])
                    .compactMap { $0["id"] as? String }
                parsedIncidents.append(StatusIncident(
                    id: id, name: name, status: st, latestUpdate: latest,
                    updatedAt: updatedAt,
                    componentIds: compIds
                ))
            }
        }

        var parsedAffected: [AffectedComponent] = []
        var parsedAll: [StatusComponent] = []
        if let raw = json["components"] as? [[String: Any]] {
            for c in raw {
                guard let id = c["id"] as? String,
                      let name = c["name"] as? String,
                      let st = c["status"] as? String else { continue }
                parsedAll.append(StatusComponent(id: id, name: name, status: st))
                if st != "operational" {
                    parsedAffected.append(AffectedComponent(id: id, name: name, status: st))
                }
            }
        }

        DispatchQueue.main.async {
            let isFirstFetch = !self.hasFetched

            self.indicator = indicator
            self.statusDescription = desc
            self.incidents = parsedIncidents
            self.affectedComponents = parsedAffected
            if !parsedAll.isEmpty {
                self.allComponents = parsedAll
                // First time we see real components: track all except Claude for Government by default
                if UserDefaults.standard.array(forKey: "tracked_component_ids") == nil {
                    let defaultIds = parsedAll
                        .filter { !$0.name.localizedCaseInsensitiveContains("Government") }
                        .map { $0.id }
                    self.selectedComponentIds = Set(defaultIds)
                    UserDefaults.standard.set(Array(self.selectedComponentIds),
                                              forKey: "tracked_component_ids")
                }
            }
            self.lastUpdated = Date()
            self.hasFetched = true
            self.onEffectiveStatusChange?()

            // Notify on transitions of EFFECTIVE (filtered) indicator
            let effective = self.effectiveIndicator
            let previous = UserDefaults.standard.string(forKey: "last_effective_indicator")
            if !isFirstFetch, let previous = previous, previous != effective {
                self.notifyStatusChange(to: effective, description: desc)
            }
            UserDefaults.standard.set(effective, forKey: "last_effective_indicator")
        }
    }

    private func notifyStatusChange(to indicator: String, description: String) {
        guard UserDefaults.standard.bool(forKey: "status_notifications_enabled") else { return }

        let notification = NSUserNotification()
        if indicator == "none" {
            notification.title = "Claude is back online"
            notification.informativeText = "All systems operational"
        } else {
            notification.title = "Claude status: \(description)"
            notification.informativeText = "Visit status.anthropic.com for details"
        }
        notification.soundName = NSUserNotificationDefaultSoundName
        NSUserNotificationCenter.default.deliver(notification)
        NSLog("📬 Sent status-change notification: \(indicator)")
    }
}

// MARK: - App Updates

struct BannerButton: Equatable {
    let label: String
    let url: URL?         // optional — opens this URL (validated)
    let action: String?   // "dismiss" closes the banner; nil = no extra side effect
    let style: String?    // "primary" | "secondary" | nil
}

struct AvailableUpdate: Equatable {
    let version: String
    let title: String
    let body: String
    let buttons: [BannerButton]
}

// Free-form message channel, decoupled from the app version. Driven by the
// `message` object in latest.json and keyed on `id` (not version), so any
// message can be sent at any time without shipping a new build. Every field is
// author-controlled — including the notification title, which is NOT possible
// on the legacy version-based channel.
struct Announcement: Equatable {
    let id: String
    let heading: String?          // optional small top line on the card (nil = none)
    let title: String
    let body: String
    let buttons: [BannerButton]
    let notify: Bool              // false = show the in-app card only, no OS notification
    let notifTitle: String        // fully custom notification title
    let notifBody: String         // fully custom notification body
}

class UpdateManager: ObservableObject {
    @Published var available: AvailableUpdate?
    @Published var announcement: Announcement?

    // Served directly from the repo via GitHub — free, unlimited, no Vercel meter.
    // Same file as website/latest.json so existing v1.1 users on Vercel see the same JSON.
    private let endpoint = URL(string: "https://raw.githubusercontent.com/Artzainnn/ClaudeUsageBar/main/website/latest.json")!

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private static let allowedHostSuffixes = [
        "github.com",
        "claudeusagebar.com"
    ]

    static func isSafeURL(_ url: URL) -> Bool {
        guard url.scheme == "https" else { return false }
        guard let host = url.host?.lowercased() else { return false }
        return allowedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    }

    private static func parseButtons(from json: [String: Any]) -> [BannerButton] {
        // Explicit `buttons` array (new schema, supports any combination)
        if let raw = json["buttons"] as? [[String: Any]] {
            return raw.compactMap { dict -> BannerButton? in
                guard let label = dict["label"] as? String, !label.isEmpty else { return nil }
                let urlStr = dict["url"] as? String
                let url = urlStr.flatMap { URL(string: $0) }
                if let url = url, !isSafeURL(url) { return nil }   // reject unsafe URLs
                return BannerButton(
                    label: label,
                    url: url,
                    action: dict["action"] as? String,
                    style: dict["style"] as? String
                )
            }
        }
        // Back-compat: legacy `download_url` builds the default 2-button layout
        if let urlStr = json["download_url"] as? String,
           let url = URL(string: urlStr),
           isSafeURL(url) {
            return [
                BannerButton(label: "Download", url: url, action: nil, style: "primary"),
                BannerButton(label: "Later",    url: nil, action: "dismiss", style: nil)
            ]
        }
        return []
    }

    func fetch() {
        let request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                NSLog("⚠️ Update fetch failed or invalid payload")
                return
            }

            // ---- Legacy version-update channel (for real releases; also what
            //      pre-1.3.1 apps rely on). Optional — absent fields = no update.
            let updatePayload: AvailableUpdate? = {
                guard let version = json["version"] as? String,
                      let title = json["title"] as? String,
                      let body = json["description"] as? String else { return nil }
                return AvailableUpdate(version: version, title: title, body: body,
                                       buttons: Self.parseButtons(from: json))
            }()

            // ---- Free-form message channel (`message` object, keyed on `id`).
            //      Every field author-controlled, including the notification title.
            let announcementPayload: Announcement? = {
                guard let msg = json["message"] as? [String: Any],
                      let id = msg["id"] as? String, !id.isEmpty else { return nil }
                let title = msg["title"] as? String ?? ""
                let body  = msg["body"]  as? String ?? ""
                let notif = msg["notification"] as? [String: Any]
                return Announcement(
                    id: id,
                    heading: msg["heading"] as? String,
                    title: title,
                    body: body,
                    buttons: Self.parseButtons(from: msg),
                    notify: (msg["notify"] as? Bool) ?? true,
                    notifTitle: (notif?["title"] as? String) ?? (title.isEmpty ? "ClaudeUsageBar" : title),
                    notifBody:  (notif?["body"]  as? String) ?? body
                )
            }()

            DispatchQueue.main.async {
                // First-seen times decide which banner wins when both are live.
                let d = UserDefaults.standard
                let now = Date().timeIntervalSince1970
                if let update = updatePayload, self.isNewer(remote: update.version, than: self.currentVersion),
                   d.string(forKey: "update_seen_version") != update.version {
                    d.set(update.version, forKey: "update_seen_version")
                    d.set(now, forKey: "update_seen_at")
                }
                if let ann = announcementPayload, d.string(forKey: "message_seen_id") != ann.id {
                    d.set(ann.id, forKey: "message_seen_id")
                    d.set(now, forKey: "message_seen_at")
                }

                // Version-update channel
                if let update = updatePayload, self.isNewer(remote: update.version, than: self.currentVersion) {
                    if self.available != update {
                        self.available = update
                        NSLog("⬆️ Update available: \(update.version)")
                    }
                    let lastNotified = UserDefaults.standard.string(forKey: "last_notified_update_version")
                    if lastNotified != update.version {
                        let n = NSUserNotification()
                        n.title = "ClaudeUsageBar \(update.version) is available"
                        n.informativeText = update.title
                        n.soundName = NSUserNotificationDefaultSoundName
                        NSUserNotificationCenter.default.deliver(n)
                        UserDefaults.standard.set(update.version, forKey: "last_notified_update_version")
                        NSLog("📬 Sent update notification for \(update.version)")
                    }
                } else {
                    self.available = nil
                }

                // Message channel — notify once per `id`. On the very first run
                // that supports messages, seed the current id WITHOUT notifying so
                // updating from an older version doesn't re-ping the live message.
                if let ann = announcementPayload {
                    let dismissed = UserDefaults.standard.string(forKey: "dismissed_message_id")
                    self.announcement = (dismissed == ann.id) ? nil : ann

                    let lastShown = UserDefaults.standard.string(forKey: "last_shown_message_id")
                    if lastShown == nil {
                        UserDefaults.standard.set(ann.id, forKey: "last_shown_message_id")   // seed, no notif
                    } else if lastShown != ann.id {
                        if ann.notify {
                            let n = NSUserNotification()
                            n.title = ann.notifTitle
                            n.informativeText = ann.notifBody
                            n.soundName = NSUserNotificationDefaultSoundName
                            NSUserNotificationCenter.default.deliver(n)
                            NSLog("📬 Sent message notification for id \(ann.id)")
                        }
                        UserDefaults.standard.set(ann.id, forKey: "last_shown_message_id")
                    }
                } else {
                    self.announcement = nil
                }
            }
        }.resume()
    }

    enum Banner { case none, message, update }

    /// When a message card and an update banner are both live, the popover shows the
    /// one published last (first seen most recently), so a newer update or message
    /// replaces an older card even if it was never closed. Ties go to the update.
    static func pickBanner(hasMessage: Bool, hasUpdate: Bool,
                           messageSeenAt: Double, updateSeenAt: Double) -> Banner {
        switch (hasMessage, hasUpdate) {
        case (false, false): return .none
        case (true, false): return .message
        case (false, true): return .update
        case (true, true): return updateSeenAt >= messageSeenAt ? .update : .message
        }
    }

    var visibleBanner: Banner {
        let d = UserDefaults.standard
        return Self.pickBanner(hasMessage: announcement != nil,
                               hasUpdate: available != nil && !isCurrentDismissed,
                               messageSeenAt: d.double(forKey: "message_seen_at"),
                               updateSeenAt: d.double(forKey: "update_seen_at"))
    }

    func dismissCurrent() {
        // Dismiss the banner on screen; the other one, if any, shows next.
        if visibleBanner == .message, let id = announcement?.id {
            UserDefaults.standard.set(id, forKey: "dismissed_message_id")
            announcement = nil
            return
        }
        if let v = available?.version {
            UserDefaults.standard.set(v, forKey: "dismissed_update_version")
        }
        available = nil
    }

    var isCurrentDismissed: Bool {
        guard let v = available?.version else { return false }
        return UserDefaults.standard.string(forKey: "dismissed_update_version") == v
    }

    private func isNewer(remote: String, than current: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let c = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(r.count, c.count) {
            let a = i < r.count ? r[i] : 0
            let b = i < c.count ? c[i] : 0
            if a != b { return a > b }
        }
        return false
    }
}

// Custom NSTextField that properly handles paste
class CustomTextField: NSTextField {
    var onTextChange: ((String) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            if (event.modifierFlags.contains(.command)) {
                switch event.charactersIgnoringModifiers {
                case "v":
                    if let string = NSPasteboard.general.string(forType: .string) {
                        self.stringValue = string
                        onTextChange?(string)
                        NSLog("ClaudeUsage: Pasted text length: \(string.count)")
                        return true
                    }
                case "a":
                    self.currentEditor()?.selectAll(nil)
                    return true
                case "c":
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.stringValue, forType: .string)
                    return true
                case "x":
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.stringValue, forType: .string)
                    self.stringValue = ""
                    onTextChange?("")
                    return true
                default:
                    break
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        onTextChange?(self.stringValue)
    }
}

// Custom TextView that ensures keyboard commands work
class PasteableNSTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers {
            case "v": // Paste
                paste(nil)
                return true
            case "c": // Copy
                copy(nil)
                return true
            case "x": // Cut
                cut(nil)
                return true
            case "a": // Select All
                selectAll(nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// Multi-line text field with proper paste support
struct PasteableTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let textView = PasteableNSTextView()

        textView.isEditable = true
        textView.isSelectable = true
        textView.font = NSFont.systemFont(ofSize: 11)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.isRichText = false
        textView.delegate = context.coordinator
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.usesFindBar = false
        textView.isGrammarCheckingEnabled = false
        textView.allowsUndo = true

        // Enable wrapping
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? PasteableNSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PasteableTextField

        init(_ parent: PasteableTextField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Settings window

/// One row of a classic preferences pane: a right-aligned label column with the
/// controls stacked to its right (as in Safari's or Mail's settings).
private struct SettingsRow<Content: View>: View {
    let label: String
    /// Controls line up on the label's baseline; `.center` suits non-text
    /// content, such as the icon previews.
    var alignment: VerticalAlignment = .firstTextBaseline
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: alignment, spacing: 8) {
            Text(label + ":")
                .frame(width: 130, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private extension View {
    /// Stretches a segmented picker across its settings row, to the right
    /// margin. Needs macOS 26; earlier, the picker keeps its label width.
    @ViewBuilder func settingsRowWidth() -> some View {
        if #available(macOS 26.0, *) {
            frame(maxWidth: .infinity).buttonSizing(.flexible)
        } else {
            self
        }
    }
}

/// Help text under a settings control.
private struct SettingsCaption: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shared layout for every settings tab.
private struct SettingsPane<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            content
        }
        .padding(20)
        .frame(width: 480, alignment: .topLeading)
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var usageManager: UsageManager
    @AppStorage("reset_time_style") private var resetTimeStyle: String = "countdown"

    var body: some View {
        SettingsPane {
            SettingsRow(label: "Startup") {
                Toggle("Open at login", isOn: Binding(
                    get: { usageManager.openAtLogin },
                    set: { newValue in
                        usageManager.openAtLogin = newValue
                        usageManager.applyLoginItem(newValue)
                        usageManager.saveSettings()
                    }
                ))
                SettingsCaption("Launch app automatically when you log in")
            }

            SettingsRow(label: "Notifications") {
                Toggle("Usage notifications", isOn: Binding(
                    get: { usageManager.usageNotificationsEnabled },
                    set: { newValue in
                        usageManager.usageNotificationsEnabled = newValue
                        usageManager.saveSettings()
                    }
                ))
                SettingsCaption("Get alerts at 25%, 50%, 75% and 90% of your usage limit")

                Toggle("Status notifications", isOn: Binding(
                    get: { usageManager.statusNotificationsEnabled },
                    set: { newValue in
                        usageManager.statusNotificationsEnabled = newValue
                        usageManager.saveSettings()
                    }
                ))
                .padding(.top, 4)
                SettingsCaption("Get alerts when tracked Claude services have an outage")

                Button("Test Notification") {
                    usageManager.sendTestNotification()
                }
                .padding(.top, 4)
            }

            SettingsRow(label: "Show reset times as") {
                Picker("Show reset times as", selection: $resetTimeStyle) {
                    Text("Time left").tag("countdown")
                    Text("Date").tag("date")
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            SettingsRow(label: "Keyboard shortcut") {
                Toggle("Toggle popup with ⌘U", isOn: Binding(
                    get: { usageManager.shortcutEnabled },
                    set: { newValue in
                        usageManager.shortcutEnabled = newValue
                        usageManager.saveSettings()
                        (NSApplication.shared.delegate as? AppDelegate)?.setShortcutEnabled(newValue)
                    }
                ))
                SettingsCaption("Works from anywhere. Disable if it conflicts with other apps.")

                if usageManager.shortcutEnabled && !usageManager.isAccessibilityEnabled {
                    Button("Grant Accessibility Permission") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .padding(.top, 4)
                    SettingsCaption("Accessibility permission may be needed for the shortcut to work in all apps")
                }
            }

            SettingsRow(label: "Pace marker") {
                Toggle("Show pace marker", isOn: Binding(
                    get: { usageManager.paceMarkerEnabled },
                    set: { newValue in
                        usageManager.paceMarkerEnabled = newValue
                        usageManager.saveSettings()
                    }
                ))
                SettingsCaption("Mark where usage should be by now, based on how far into the reset window you are")
            }
        }
    }
}

struct StatusAlertsSettingsView: View {
    @ObservedObject var statusManager: StatusManager

    var body: some View {
        SettingsPane {
            SettingsRow(label: "Services to track") {
                ForEach(statusManager.allComponents) { component in
                    Toggle(component.name, isOn: Binding(
                        get: { statusManager.isTracked(component.id) },
                        set: { _ in statusManager.toggleComponent(component.id) }
                    ))
                }
                SettingsCaption("Only tick the Claude services you use. Status issues with unticked services won't be shown or trigger alerts.")
                    .padding(.top, 4)
            }
        }
    }
}

/// The status item as it would look on a menu bar of the given brightness.
private struct MenuBarIconSwatch: View {
    let session: Int
    let weekly: Int
    let status: ServiceStatus
    let options: IconOptions
    let darkBar: Bool

    var body: some View {
        let foreground: Color = darkBar ? .white : .black
        HStack(spacing: 0) {
            let image = StatusIconRenderer.image(session: session, weekly: weekly, status: status,
                                                 options: options, darkBar: darkBar)
            // Template images are tinted by the real menu bar; tint by hand here.
            if options.monochrome {
                Image(nsImage: image).renderingMode(.template).foregroundColor(foreground)
            } else {
                Image(nsImage: image)
            }
            let title = StatusIconRenderer.title(percent: session, options: options)
            if !title.isEmpty {
                Text(title)
                    .font(Font(NSFont.menuBarFont(ofSize: 0)))
                    .foregroundColor(foreground)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 24)
    }
}

/// Live preview of the menu bar icon in three usage states, on a menu bar
/// matching the current macOS light/dark setting. Rings adds a second row
/// showing the centre spark's service status states.
private struct MenuBarIconPreview: View {
    let options: IconOptions

    // Read from the system setting, which is what the menu bar follows.
    @State private var systemIsDark = MenuBarIconPreview.readSystemIsDark()

    private static func readSystemIsDark() -> Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    private typealias Sample = (label: String, session: Int, weekly: Int, status: ServiceStatus)

    // Usage states, all clear: this row is about usage, not service status.
    private let usageSamples: [Sample] = [
        ("Topped up", 15, 10, .operational),
        ("Low", 78, 60, .operational),
        // Just over the 90% red threshold rather than nearer 100%: the round
        // caps close up a smaller gap, and the rings then read as full circles.
        ("Very low", 91, 90, .operational)
    ]

    // Service status states at a fixed low usage, so only the spark changes.
    private let statusSamples: [Sample] = [
        ("Claude up", 15, 10, .operational),
        ("Degraded", 15, 10, .minor),
        ("Outage", 15, 10, .critical)
    ]

    private func row(_ samples: [Sample]) -> some View {
        HStack(spacing: 12) {
            ForEach(samples, id: \.label) { sample in
                VStack(spacing: 6) {
                    MenuBarIconSwatch(session: sample.session, weekly: sample.weekly,
                                      status: sample.status, options: options,
                                      darkBar: systemIsDark)
                    Text(sample.label)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsRow(label: "Usage", alignment: .center) {
                row(usageSamples)
            }
            // Only the rings' centre spark shows service status.
            if options.style == .rings {
                SettingsRow(label: "Claude Status", alignment: .center) {
                    row(statusSamples)
                }
            }
        }
        .task {
            let themeChanged = Notification.Name("AppleInterfaceThemeChangedNotification")
            for await _ in DistributedNotificationCenter.default.notifications(named: themeChanged) {
                // The defaults key can lag the notification; re-read a tick later.
                try? await Task.sleep(nanoseconds: 100_000_000)
                systemIsDark = Self.readSystemIsDark()
            }
        }
    }
}

struct AppearanceSettingsView: View {
    @ObservedObject var usageManager: UsageManager
    @AppStorage("appearance_mode") private var appearanceMode: String = "system"
    @AppStorage(IconOptions.styleKey) private var iconStyle: String = IconStyle.spark.rawValue
    @AppStorage(IconOptions.monochromeKey) private var monochrome: Bool = false
    @AppStorage(IconOptions.showPercentageKey) private var showPercentage: Bool = true
    // Developer-only rings tuning; see IconTuning.
    @AppStorage(IconTuning.developerEnabledKey) private var tuneRingsEnabled: Bool = false
    @AppStorage(IconTuning.ringRadiusKey) private var ringRadius: Double = IconTuning.defaultRingRadius
    @AppStorage(IconTuning.ringStrokeKey) private var ringStroke: Double = IconTuning.defaultRingStroke
    @AppStorage(IconTuning.ringGapKey) private var ringGap: Double = IconTuning.defaultRingGap
    @AppStorage(IconTuning.sparkWidthKey) private var sparkWidth: Double = IconTuning.defaultSparkWidth

    private var iconOptions: IconOptions {
        IconOptions(showPercentage: showPercentage,
                    monochrome: monochrome,
                    style: IconStyle(rawValue: iconStyle) ?? .spark,
                    tuning: tuning)
    }

    private var tuning: IconTuning {
        IconTuning(ringRadius: ringRadius, ringStroke: ringStroke, ringGap: ringGap, sparkWidth: sparkWidth)
    }

    // Revealed by option-click, and kept visible while customized; see IconTuning.
    private var showsTuning: Bool { tuneRingsEnabled || tuning.isCustomized }

    // One developer tuning slider with its label and value readout.
    private func tuningSlider(_ label: String, value: Binding<Double>,
                              in range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .frame(width: 44, alignment: .leading)
            Slider(value: value, in: range, step: 0.25)
                .onChange(of: value.wrappedValue) { _ in refreshStatusIcon() }
            Text(String(format: "%.2f pt", value.wrappedValue))
                .font(.system(.caption, design: .monospaced))
                .frame(width: 56, alignment: .trailing)
        }
    }

    private func refreshStatusIcon() {
        (NSApplication.shared.delegate as? AppDelegate)?.refreshStatusIcon()
    }

    var body: some View {
        SettingsPane {
            MenuBarIconPreview(options: iconOptions)

            Divider()

            SettingsRow(label: "Palette") {
                Picker("Palette", selection: $monochrome) {
                    Text("Color").tag(false)
                    Text("Monochrome").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .settingsRowWidth()
                .onChange(of: monochrome) { _ in refreshStatusIcon() }
            }

            SettingsRow(label: "Menu Bar Icon") {
                Picker("Menu Bar Icon", selection: $iconStyle) {
                    Text("Spark").tag(IconStyle.spark.rawValue)
                    Text("Rings").tag(IconStyle.rings.rawValue)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .settingsRowWidth()
                .onChange(of: iconStyle) { _ in refreshStatusIcon() }
                // Both captions are always laid out, so the pane keeps its
                // height when the caption hides (colored spark has none).
                let isRings = iconOptions.style == .rings
                ZStack(alignment: .topLeading) {
                    SettingsCaption("Outer ring is the session limit, inner is the weekly limit.")
                        .opacity(isRings ? 1 : 0)
                    SettingsCaption("The spark shrinks as you approach your limit.")
                        .opacity(!isRings && monochrome ? 1 : 0)
                }
            }

            if showsTuning && iconOptions.style == .rings {
                SettingsRow(label: "Tune Rings") {
                    tuningSlider("Radius", value: $ringRadius, in: 4...9)   // 9 = canvas edge
                    tuningSlider("Stroke", value: $ringStroke, in: 0.5...4)
                    tuningSlider("Gap", value: $ringGap, in: 0...3)
                    tuningSlider("Spark", value: $sparkWidth, in: 0...12)   // 0 = no spark
                    HStack(spacing: 8) {
                        Button("Reset") {
                            ringRadius = IconTuning.defaultRingRadius
                            ringStroke = IconTuning.defaultRingStroke
                            ringGap = IconTuning.defaultRingGap
                            sparkWidth = IconTuning.defaultSparkWidth
                        }
                        // Customized values keep the sliders on screen, so
                        // hiding needs a Reset first.
                        Button("Hide") {
                            tuneRingsEnabled = false
                        }
                        .disabled(tuning.isCustomized)
                    }
                    .padding(.top, 2)
                    SettingsCaption(tuning.isCustomized
                                    ? "Reset to the defaults to hide these"
                                    : "Option-click Appearance to show these again")
                }
            }

            SettingsRow(label: "Percentage") {
                // The number follows the weekly limit on plans with no 5-hour
                // session (see UsageManager.updateStatusBar). Until the first
                // fetch the plan is unknown, so assume the common session case.
                Toggle(usageManager.hasFetchedData && !usageManager.hasSession
                           ? "Show percentage of weekly limit used"
                           : "Show percentage of session used",
                       isOn: $showPercentage)
                    .onChange(of: showPercentage) { _ in refreshStatusIcon() }
            }

            SettingsRow(label: "Popup Appearance") {
                Picker("Popup Appearance", selection: $appearanceMode) {
                    Text("System (match macOS setting)").tag("system")
                    Text("Dark").tag("dark")
                    Text("Light").tag("light")
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .onChange(of: appearanceMode) { _ in
                    (NSApplication.shared.delegate as? AppDelegate)?.applyAppearancePreference()
                }
            }
        }
    }
}

struct SessionCookieSettingsView: View {
    @ObservedObject var usageManager: UsageManager
    @State private var cookieInput: String = ""
    @State private var savedCookiePreview: String?

    private func loadSavedCookiePreview() {
        if let savedCookie = UserDefaults.standard.string(forKey: "claude_session_cookie"), !savedCookie.isEmpty {
            savedCookiePreview = String(savedCookie.prefix(20)) + "..."
        } else {
            savedCookiePreview = nil
        }
    }

    var body: some View {
        SettingsPane {
            SettingsRow(label: "How to get it") {
                VStack(alignment: .leading, spacing: 2) {
                    Text("1. Go to Settings > Usage on claude.ai")
                    Text("2. Press F12 (or Cmd+Option+I)")
                    Text("3. Go to the Network tab")
                    Text("4. Refresh the page, click the 'usage' request")
                    Text("5. Find 'Cookie' in Request Headers")
                    Text("6. Copy the full cookie value")
                    // Hidden "6. " indents the continuation line to the step text.
                    HStack(spacing: 0) {
                        Text("6. ").hidden()
                        Text("(starts with ")
                            + Text("anthropic-device-id=").font(.system(.caption, design: .monospaced))
                            + Text("...)")
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
                Button("View tutorial →") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/Artzainnn/ClaudeUsageBar/blob/main/setup-guide.png")!)
                }
                .buttonStyle(.link)
                .font(.caption)
                .padding(.top, 2)
            }

            SettingsRow(label: "Session cookie") {
                PasteableTextField(text: $cookieInput, placeholder: "Paste cookie here...")
                    .frame(height: 80)
                    // NSTextView has no placeholder, so draw one while the field is
                    // empty: the saved cookie's start, as a hint that one is stored.
                    // Being placeholder only, it can't be saved back by mistake.
                    .overlay(alignment: .topLeading) {
                        if cookieInput.isEmpty {
                            Text(savedCookiePreview ?? "Paste cookie here...")
                                .font(.system(size: 11))
                                .foregroundColor(Color(nsColor: .placeholderTextColor))
                                .padding(.leading, 10) // bezel + text inset + line padding
                                .padding(.top, 5)      // bezel + text inset
                                .allowsHitTesting(false)
                        }
                    }
                    // The AppKit text view has no baseline SwiftUI can see, so put it
                    // at the first line (bezel + text inset + ascender) for the label.
                    .alignmentGuide(.firstTextBaseline) { _ in
                        2 + 4 + NSFont.systemFont(ofSize: 11).ascender
                    }
                HStack(spacing: 8) {
                    Button("Save Cookie & Fetch") {
                        NSLog("ClaudeUsage: Save clicked, input length: \(cookieInput.count)")
                        if cookieInput.isEmpty {
                            usageManager.errorMessage = "Cookie field is empty!"
                        } else {
                            usageManager.saveSessionCookie(cookieInput)
                            usageManager.fetchUsage()
                            usageManager.errorMessage = "Cookie saved, fetching..."
                            cookieInput = ""
                            loadSavedCookiePreview()
                        }
                    }

                    if usageManager.hasFetchedData {
                        Button("Clear Cookie") {
                            cookieInput = ""
                            usageManager.clearSessionCookie()
                            loadSavedCookiePreview()
                        }
                    }
                }
                .padding(.top, 4)

                if let message = usageManager.errorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear(perform: loadSavedCookiePreview)
    }
}

/// Order of the Settings window's tabs; raw values are tab indexes.
enum SettingsTab: Int {
    case general, sessionCookie, statusAlerts, appearance
}

/// Toolbar-tab controller that resizes the window to fit each tab, keeping the
/// top edge in place, like classic Mac preference windows.
private final class SettingsTabViewController: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        // Option-click on Appearance reveals the developer rings tuning
        // (switched back off from its own Hide button).
        if selectedTabViewItemIndex == SettingsTab.appearance.rawValue,
           NSEvent.modifierFlags.contains(.option) {
            UserDefaults.standard.set(true, forKey: IconTuning.developerEnabledKey)
            (NSApplication.shared.delegate as? AppDelegate)?.refreshStatusIcon()
        }
        fitWindowToSelectedTab(animated: true)
    }

    // macOS 13+: hosting controllers report SwiftUI size changes (e.g. the
    // Accessibility button appearing), so the window follows.
    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        if viewController === tabView.selectedTabViewItem?.viewController {
            fitWindowToSelectedTab(animated: true)
        }
    }

    func fitWindowToSelectedTab(animated: Bool) {
        guard let window = view.window,
              let contentView = window.contentView,
              let item = tabView.selectedTabViewItem,
              let tabContent = item.view else { return }
        // Prefer the size SwiftUI publishes: the hosting view's fittingSize is
        // held to its current frame by the tab view, so when the content grows
        // (e.g. the rings tuning sliders appear) it can report the old height,
        // leaving the content centred and clipped at the top and bottom.
        var target = item.viewController?.preferredContentSize ?? .zero
        if target.width <= 0 || target.height <= 0 {
            target = tabContent.fittingSize
        }
        let delta = NSSize(width: target.width - contentView.frame.width,
                           height: target.height - contentView.frame.height)
        guard delta != .zero else { return }
        var frame = window.frame
        frame.size.width += delta.width
        frame.size.height += delta.height
        frame.origin.y -= delta.height
        // Keep the top edge in place, unless growing would push the bottom off
        // screen; then slide the window up, but never above the menu bar.
        if let visible = window.screen?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = min(visible.minY, visible.maxY - frame.height)
        }
        window.setFrame(frame, display: true, animate: animated && window.isVisible)
    }
}

final class SettingsWindowController: NSWindowController {
    private var hasBeenShown = false

    convenience init(usageManager: UsageManager, statusManager: StatusManager) {
        let tabs = SettingsTabViewController()
        tabs.tabStyle = .toolbar
        // Order must match SettingsTab.
        tabs.addTabViewItem(Self.tab(GeneralSettingsView(usageManager: usageManager),
                                     label: "General", symbol: "gearshape"))
        tabs.addTabViewItem(Self.tab(SessionCookieSettingsView(usageManager: usageManager),
                                     label: "Session Cookie", symbol: "key"))
        tabs.addTabViewItem(Self.tab(StatusAlertsSettingsView(statusManager: statusManager),
                                     label: "Status Alerts", symbol: "exclamationmark.triangle"))
        tabs.addTabViewItem(Self.tab(AppearanceSettingsView(usageManager: usageManager),
                                     label: "Appearance", symbol: "paintpalette"))

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        self.init(window: window)
    }

    private static func tab<V: View>(_ view: V, label: String, symbol: String) -> NSTabViewItem {
        let host = NSHostingController(rootView: view)
        host.title = label // propagated to the window title for the selected tab
        if #available(macOS 13.0, *) {
            host.sizingOptions = .preferredContentSize
        }
        let item = NSTabViewItem(viewController: host)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }

    /// Shows the window, switching to `tab` if given (otherwise keeps the last one).
    func show(tab: SettingsTab? = nil) {
        guard let window = window,
              let tabs = window.contentViewController as? SettingsTabViewController else { return }
        if let tab = tab {
            tabs.selectedTabViewItemIndex = tab.rawValue
        }
        tabs.fitWindowToSelectedTab(animated: false)
        if !hasBeenShown {
            window.center()
            hasBeenShown = true
        }
        // Accessory apps aren't activated by showing a window; without this the
        // window opens behind the frontmost app.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

struct UsageView: View {
    @ObservedObject var usageManager: UsageManager
    @ObservedObject var statusManager: StatusManager
    @ObservedObject var updateManager: UpdateManager
    @State private var showingStatusDetails: Bool = false
    @State private var measuredHeight: CGFloat = 250
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("reset_time_style") private var resetTimeStyle: String = "countdown"
    @State private var now = Date()
    private let minuteTicker = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    private let maxPopupHeight: CGFloat = 600

    var body: some View {
        ScrollView {
            content
                .padding()
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: ContentHeightKey.self, value: geo.size.height)
                    }
                )
        }
        .frame(width: 360, height: min(max(measuredHeight, 100), maxPopupHeight))
        // Dark: light scrim over the native material — between fully native
        // (too transparent) and the v1.3.2 0.62 scrim (read as "too dark").
        // TEST VALUE on ClaudeUsageBar only; CodexUsageBar stays fully native.
        // Light: near-opaque backing, or a dark desktop bleeds through as
        // murky blue-gray when forced.
        .background(
            colorScheme == .dark
                ? Color(red: 0.07, green: 0.07, blue: 0.08).opacity(0.3)
                : Color.white.opacity(0.85)
        )
        .onPreferenceChange(ContentHeightKey.self) { value in
            guard value > 0 else { return }
            measuredHeight = value
        }
        .onReceive(minuteTicker) { now = $0 }
        .onAppear {
            now = Date()
            usageManager.updatePercentages()
        }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("Claude Usage")
                    .font(.headline)
                Spacer()
                HStack(spacing: 8) {
                    Button(action: {
                        (NSApplication.shared.delegate as? AppDelegate)?.showSettings()
                    }) {
                        Image(systemName: "gearshape")
                    }
                    .help("Settings")
                    .accessibilityLabel("Settings")
                    Button(action: {
                        NSApplication.shared.terminate(nil)
                    }) {
                        Image(systemName: "power")
                    }
                    .help("Quit ClaudeUsageBar")
                    .accessibilityLabel("Quit ClaudeUsageBar")
                }
                .buttonStyle(OutlinedIconButtonStyle())
            }
            .padding(.bottom, 4)

            // Free-form message banner (author-controlled). Takes priority over
            // the version-update banner when both are present.
            if updateManager.visibleBanner == .message, let ann = updateManager.announcement {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let heading = ann.heading, !heading.isEmpty {
                            Text(heading)
                                .font(.caption)
                                .fontWeight(.semibold)
                        }
                        Spacer()
                        Button(action: { updateManager.dismissCurrent() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(Color.secondaryText)
                        }
                        .buttonStyle(.borderless)
                    }
                    if !ann.title.isEmpty {
                        Text(ann.title)
                            .font(.caption)
                    }
                    if !ann.body.isEmpty {
                        Text(ann.body)
                            .font(.caption2)
                            .foregroundColor(Color.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !ann.buttons.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(ann.buttons.indices, id: \.self) { i in
                                bannerButton(ann.buttons[i])
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(6)
            }

            // App update banner (version-based). Shares the slot with the message
            // card; the more recently published of the two is shown.
            if updateManager.visibleBanner == .update, let update = updateManager.available {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("⬆️")
                        Text("Version \(update.version) available")
                            .font(.caption)
                            .fontWeight(.semibold)
                        Spacer()
                        Button(action: { updateManager.dismissCurrent() }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(Color.secondaryText)
                        }
                        .buttonStyle(.borderless)
                    }
                    Text(update.title)
                        .font(.caption)
                    Text(update.body)
                        .font(.caption2)
                        .foregroundColor(Color.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if !update.buttons.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(update.buttons.indices, id: \.self) { i in
                                bannerButton(update.buttons[i])
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(6)
            }

            if let error = usageManager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding(.bottom, 8)
            }

            // Only show usage if data has been fetched
            if !usageManager.hasFetchedData {
                VStack(alignment: .leading, spacing: 8) {
                    Text("👋 Welcome! Set your session cookie to get started.")
                        .font(.subheadline)
                        .foregroundColor(Color.secondaryText)
                    Button("Set Session Cookie…") {
                        (NSApplication.shared.delegate as? AppDelegate)?.showSettings(tab: .sessionCookie)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 8)
            }

            // Session Usage: hidden at 0% and on plans without a 5-hour limit
            if usageManager.hasFetchedData {
            if usageManager.hasSession && usageManager.sessionUsage >= 1 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Session (5 hour)")
                        .font(.subheadline)
                    Spacer()
                    if let resetTime = usageManager.sessionResetsAt {
                        Text(resetText(resetTime, includeDate: false)).help(resetHelp(resetTime, includeDate: false))
                            .font(.caption)
                            .foregroundColor(Color.secondaryText)
                    }
                }

                UsageBar(value: usageManager.sessionPercentage,
                         color: colorForPercentage(usageManager.sessionPercentage),
                         pace: paceMarker(used: usageManager.sessionPercentage, resetsAt: usageManager.sessionResetsAt, window: PaceWindow.session))

                Text("\(Int(usageManager.sessionPercentage * 100))% used")
                    .font(.caption)
                    .foregroundColor(Color.secondaryText)
            }
            }

            // Weekly Usage
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Weekly (7 day)")
                        .font(.subheadline)
                    Spacer()
                    if let resetTime = usageManager.weeklyResetsAt {
                        Text(resetText(resetTime)).help(resetHelp(resetTime))
                            .font(.caption)
                            .foregroundColor(Color.secondaryText)
                    }
                }

                UsageBar(value: usageManager.weeklyPercentage,
                         color: colorForPercentage(usageManager.weeklyPercentage),
                         pace: paceMarker(used: usageManager.weeklyPercentage, resetsAt: usageManager.weeklyResetsAt, window: PaceWindow.weekly))

                Text("\(Int(usageManager.weeklyPercentage * 100))% used")
                    .font(.caption)
                    .foregroundColor(Color.secondaryText)
            }

            // Weekly Sonnet Usage (only show if available)
            if usageManager.hasWeeklySonnet && usageManager.hasFetchedData {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Weekly Sonnet (7 day)")
                            .font(.subheadline)
                        Spacer()
                        if let resetTime = usageManager.weeklySonnetResetsAt {
                            Text(resetText(resetTime)).help(resetHelp(resetTime))
                                .font(.caption)
                                .foregroundColor(Color.secondaryText)
                        }
                    }

                    UsageBar(value: usageManager.weeklySonnetPercentage,
                             color: colorForPercentage(usageManager.weeklySonnetPercentage),
                             pace: paceMarker(used: usageManager.weeklySonnetPercentage, resetsAt: usageManager.weeklySonnetResetsAt, window: PaceWindow.weekly))

                    Text("\(Int(usageManager.weeklySonnetPercentage * 100))% used")
                        .font(.caption)
                        .foregroundColor(Color.secondaryText)
                }
            }

            // Weekly Fable Usage — only surfaced once usage is above 1%
            // (new model, counted separately; hidden while idle to avoid clutter).
            if usageManager.hasWeeklyFable && usageManager.hasFetchedData && usageManager.weeklyFableUsage >= 1 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Weekly Fable (7 day)")
                            .font(.subheadline)
                        Spacer()
                        if let resetTime = usageManager.weeklyFableResetsAt {
                            Text(resetText(resetTime)).help(resetHelp(resetTime))
                                .font(.caption)
                                .foregroundColor(Color.secondaryText)
                        }
                    }

                    UsageBar(value: usageManager.weeklyFablePercentage,
                             color: colorForPercentage(usageManager.weeklyFablePercentage),
                             pace: paceMarker(used: usageManager.weeklyFablePercentage, resetsAt: usageManager.weeklyFableResetsAt, window: PaceWindow.weekly))

                    Text("\(Int(usageManager.weeklyFablePercentage * 100))% used")
                        .font(.caption)
                        .foregroundColor(Color.secondaryText)
                }
            }

            // Claude session credits: shown from the first cent used; hidden while
            // untouched or when the account has no allowance.
            if usageManager.sessionCreditsLimit > 0, usageManager.sessionCreditsUsed >= 0.01 {
                let used = usageManager.sessionCreditsUsed
                let limit = usageManager.sessionCreditsLimit
                let left = max(0, limit - used)
                let money: (Double) -> String = { v in
                    v == v.rounded() ? String(format: "$%.0f", v) : String(format: "$%.2f", v)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Claude session credits")
                            .font(.subheadline)
                        Spacer()
                        if let resetTime = usageManager.sessionCreditsResetsAt {
                            Text(resetText(resetTime)).help(resetHelp(resetTime))
                                .font(.caption)
                                .foregroundColor(Color.secondaryText)
                        }
                    }

                    UsageBar(value: used / limit, color: colorForPercentage(used / limit))

                    Text("\(money(left)) of \(money(limit)) left")
                        .font(.caption)
                        .foregroundColor(Color.secondaryText)
                }
            }

            // Usage credits (pay-as-you-go). Only shown once credits are actually
            // used; links out to manage credits on claude.ai.
            if usageManager.hasCreditUsage || usageManager.freeCreditsMinor > 0 {
                let spentMinor = usageManager.extraSpentMinor
                let limitMinor = usageManager.extraLimitMinor
                let pct = limitMinor > 0 ? Double(spentMinor) / Double(limitMinor) : 0
                let pctInt = Int((pct * 100).rounded())
                // Show the exact % up to the limit; once over, just say "over limit".
                let pctLabel = pctInt > 100 ? "over limit" : "\(pctInt)%"
                let fmt: (Int) -> String = { minor in
                    let v = Double(minor) / 100.0
                    return usageManager.creditCurrency == "USD"
                        ? String(format: "$%.2f", v)
                        : String(format: "%@ %.2f", usageManager.creditCurrency, v)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Extra usage")
                            .font(.subheadline)
                        Spacer()
                        Button(action: {
                            if let url = URL(string: "https://claude.ai/new#settings/usage") {
                                NSWorkspace.shared.open(url)
                            }
                        }) {
                            Text("Manage →")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.borderless)
                    }

                    // Reset date, shortened (e.g. "Resets Aug 1") so it fits inline.
                    let shortReset: String? = usageManager.extraResetsAt.map { d in
                        let f = DateFormatter(); f.dateFormat = "MMM d"
                        return "Resets \(f.string(from: d))"
                    }

                    // Spend vs monthly limit — only when there's actual spend.
                    if usageManager.hasCreditUsage {
                        if limitMinor > 0 {
                            UsageBar(value: min(pct, 1.0),
                                     color: colorForPercentage(pct))
                        }
                        HStack {
                            Text(limitMinor > 0
                                 ? "\(fmt(spentMinor)) of \(fmt(limitMinor)) · \(pctLabel)"
                                 : "\(fmt(spentMinor)) spent")
                                .font(.caption)
                                .foregroundColor(Color.secondaryText)
                            Spacer()
                            if let r = shortReset {
                                Text(r)
                                    .font(.caption)
                                    .foregroundColor(Color.secondaryText)
                            }
                        }
                    }

                    if usageManager.freeCreditsMinor > 0 {
                        Text("\(fmt(usageManager.freeCreditsMinor)) free credits left")
                            .font(.caption2)
                            .foregroundColor(Color.secondaryText)
                            .opacity(0.85)
                    }
                }
            }

            // Discreet info line: available limit resets when there are any (as in
            // CodexUsageBar), else "No extra usage" when none is being consumed.
            // Idle Fable shows nothing at all (its bar just stays hidden).
            if usageManager.hasFetchedData && usageManager.limitResetsLeft > 0 {
                resetRow(usageManager.limitResetGrants)
            } else if usageManager.hasFetchedData
                        && !(usageManager.hasCreditUsage || usageManager.freeCreditsMinor > 0) {
                Text("No extra usage")
                    .font(.caption2)
                    .foregroundColor(Color.secondaryText)
                    .opacity(0.6)
            }
            }

            if statusManager.hasFetched {
                Divider()
            }

            // Anthropic service status (compact; expandable on issue)
            if statusManager.hasFetched {
                let effective = statusManager.effectiveIndicator
                let filteredIncidents = statusManager.filteredIncidents
                let filteredAffected = statusManager.filteredAffectedComponents
                let hasIssue = effective != "none"
                    && (!filteredIncidents.isEmpty || !filteredAffected.isEmpty)

                VStack(alignment: .leading, spacing: 8) {
                    // Compact header row
                    HStack(alignment: .top, spacing: 6) {
                        Circle()
                            .fill(statusColor(for: effective))
                            .frame(width: 8, height: 8)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(effective == "none"
                                 ? "All Claude services operational"
                                 : statusManager.statusDescription)
                                .font(.caption)
                                .foregroundColor(Color.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(statusContextLine(for: statusManager))
                                .font(.system(size: 10))
                                .foregroundColor(Color.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if hasIssue {
                            Button(action: { showingStatusDetails.toggle() }) {
                                HStack(spacing: 2) {
                                    Text(showingStatusDetails ? "Hide" : "Details")
                                    Image(systemName: showingStatusDetails ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 8))
                                }
                                .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    // Expanded panel
                    if hasIssue && showingStatusDetails {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(filteredIncidents) { incident in
                                VStack(alignment: .leading, spacing: 6) {
                                    // Title
                                    Text(incident.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .fixedSize(horizontal: false, vertical: true)

                                    // Status badge + updated time
                                    HStack(spacing: 8) {
                                        Text(incident.status.uppercased())
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(badgeColor(for: incident.status))
                                            .cornerRadius(3)
                                        if let updated = incident.updatedAt {
                                            Text("Updated \(relativeTime(updated))")
                                                .font(.caption2)
                                                .foregroundColor(Color.secondaryText)
                                        }
                                    }

                                    // Body
                                    if !incident.latestUpdate.isEmpty {
                                        Text(incident.latestUpdate)
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.top, 2)
                                    }
                                }
                            }

                            // Affected components (when no formal incident)
                            if filteredIncidents.isEmpty && !filteredAffected.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Affected services")
                                        .font(.caption2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(Color.secondaryText)
                                    ForEach(filteredAffected) { c in
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(Color.orange)
                                                .frame(width: 5, height: 5)
                                            Text(c.name).font(.caption2)
                                            Spacer()
                                            Text(componentLabel(c.status))
                                                .font(.caption2)
                                                .foregroundColor(Color.secondaryText)
                                        }
                                    }
                                }
                            }

                            Divider()

                            HStack {
                                if let lastCheck = statusManager.lastUpdated {
                                    Text("Checked \(relativeTime(lastCheck))")
                                        .font(.caption2)
                                        .foregroundColor(Color.secondaryText)
                                }
                                Spacer()
                                Button(action: {
                                    NSWorkspace.shared.open(URL(string: "https://status.claude.com")!)
                                }) {
                                    Text("Open status page →")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.10))
                        .cornerRadius(6)
                    }
                }
            }

            if usageManager.hasFetchedData {
            Divider()

            HStack {
                Text("Last updated: \(formatTime(usageManager.lastUpdated))")
                    .font(.caption)
                    .foregroundColor(Color.secondaryText)
                Spacer()
                Button("Refresh") {
                    usageManager.fetchUsage()
                    statusManager.fetch()
                    updateManager.fetch()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            }

            // Support Section
            Button(action: {
                NSWorkspace.shared.open(URL(string: "https://donate.stripe.com/3cIcN5b5H7Q8ay8bIDfIs02")!)
            }) {
                HStack(spacing: 4) {
                    Text("☕")
                    Text("Buy Dev a Coffee")
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundColor(.orange)
        }
    }

    func formatNumber(_ number: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: number)) ?? "\(number)"
    }

    func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// "5d 23h", "3h 12m" or "12m"; minutes round up so it never reads "0m" early.
    static func countdown(to date: Date, from now: Date) -> String {
        let mins = Int((date.timeIntervalSince(now) / 60).rounded(.up))
        let d = mins / 1440, h = (mins % 1440) / 60, m = mins % 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    private func timeLeft(_ date: Date) -> String {
        date <= now ? "now" : "in \(Self.countdown(to: date, from: now))"
    }

    /// Reset label, as time left or as a date per Settings > Reset times.
    /// `includeDate: false` (5-hour session) shows just the clock time in date mode.
    func resetText(_ date: Date, includeDate: Bool = true) -> String {
        resetTimeStyle == "date" ? "Resets \(formatResetTime(date, includeDate: includeDate))" : "Resets \(timeLeft(date))"
    }

    /// The other format, on hover.
    func resetHelp(_ date: Date, includeDate: Bool = true) -> String {
        resetTimeStyle == "date" ? "Resets \(timeLeft(date))" : "Resets \(formatResetTime(date, includeDate: includeDate))"
    }

    /// Right side of the reset chip: "Expires in 6d 4h" or "Until Oct 22". With several
    /// resets expiring on different days, the soonest one is what matters ("Next ...").
    func resetsExpiryText(_ grants: [ResetGrant]) -> String? {
        let ends = grants.compactMap { $0.expiresAt }
        guard let first = ends.min() else { return nil }
        let next = Set(ends).count > 1 ? "Next " : ""
        if resetTimeStyle == "date" {
            // Last usable instant: an end at local midnight would read as the next day.
            let f = DateFormatter(); f.dateFormat = "MMM d"
            let day = f.string(from: first.addingTimeInterval(-1))
            return next.isEmpty ? "Until \(day)" : "Next until \(day)"
        }
        return next.isEmpty ? "Expires \(timeLeft(first))" : "Next expires \(timeLeft(first))"
    }

    func resetRow(_ grants: [ResetGrant]) -> some View {
        let n = grants.reduce(0) { $0 + $1.count }
        return ResetRow(title: "\(n) limit reset\(n == 1 ? "" : "s") available",
                         detail: resetsExpiryText(grants),
                         help: resetsHelp(grants))
    }

    func resetsHelp(_ grants: [ResetGrant]) -> String {
        let f = DateFormatter(); f.dateFormat = "MMM d, h:mm a"
        return grants.sorted { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }.map { g in
            let count = g.count > 1 ? " (x\(g.count))" : ""
            let when = g.expiresAt.map { "expires \(f.string(from: $0))" } ?? "no expiry"
            return "\(g.title)\(count): \(when)"
        }.joined(separator: "\n")
    }

    func formatResetTime(_ date: Date, includeDate: Bool = false) -> String {
        let formatter = DateFormatter()

        if includeDate {
            // Format: "on 31 Jan 2026 at 7:59 AM"
            formatter.dateFormat = "d MMM yyyy 'at' h:mm a"
            return "on \(formatter.string(from: date))"
        } else {
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return "at \(formatter.string(from: date))"
        }
    }

    // nil whenever no honest marker can be drawn: the setting is off, or the
    // window data can't support one (see Pace.init).
    //
    // The row label already names the window ("Weekly (7 day)"), so the tooltip
    // doesn't repeat it — a longer string overflows the 360pt popup.
    func paceMarker(used: Double, resetsAt: Date?, window: TimeInterval) -> PaceMarker? {
        guard usageManager.paceMarkerEnabled,
              let pace = Pace(resetsAt: resetsAt, window: window) else { return nil }
        let usedPct = Int((used * 100).rounded())
        let expectedPct = Int((pace.expected * 100).rounded())
        // Within 2 points counts as on pace; otherwise say which side of it you are.
        let status = abs(usedPct - expectedPct) <= 2 ? "On pace"
            : usedPct > expectedPct ? "Over pace" : "Under pace"
        return PaceMarker(
            expected: pace.expected,
            tooltip: "\(status): \(usedPct)% used, \(expectedPct)% expected by now"
        )
    }


    func colorForPercentage(_ percentage: Double) -> Color {
        if percentage < 0.7 {
            return .green
        } else if percentage < 0.9 {
            return .orange
        } else {
            return .red
        }
    }

    func statusColor(for indicator: String) -> Color {
        switch indicator {
        case "none":     return .green
        case "minor":    return .yellow
        case "major":    return .orange
        case "critical": return .red
        default:         return .gray
        }
    }

    func statusLabel(for indicator: String, description: String) -> String {
        if indicator == "none" {
            return "Claude: all systems operational"
        }
        return "Claude: \(description)"
    }

    func relativeTime(_ date: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(date))
        if elapsed < 60 { return "just now" }
        if elapsed < 3600 {
            let m = elapsed / 60
            return "\(m) min\(m == 1 ? "" : "s") ago"
        }
        if elapsed < 86_400 {
            let h = elapsed / 3600
            return "\(h) hour\(h == 1 ? "" : "s") ago"
        }
        let d = elapsed / 86_400
        return "\(d) day\(d == 1 ? "" : "s") ago"
    }

    func statusContextLine(for sm: StatusManager) -> String {
        let tracked = sm.allComponents.filter { sm.selectedComponentIds.contains($0.id) }
        let trackedNames = tracked.prefix(4).map { shortName($0.name) }.joined(separator: ", ")
        let extra = tracked.count > 4 ? " +\(tracked.count - 4)" : ""
        let trackedSummary = tracked.isEmpty ? "No services tracked" : "Tracks \(trackedNames)\(extra)"

        if sm.effectiveIndicator == "none" {
            if let lastCheck = sm.lastUpdated {
                return "\(trackedSummary) · checked \(relativeTime(lastCheck))"
            }
            return trackedSummary
        }
        let affected = sm.filteredAffectedComponents
        if !affected.isEmpty {
            let names = affected.prefix(3).map { shortName($0.name) }.joined(separator: ", ")
            let more = affected.count > 3 ? " +\(affected.count - 3)" : ""
            return "Affects: \(names)\(more)"
        }
        if let lastCheck = sm.lastUpdated {
            return "Checked \(relativeTime(lastCheck))"
        }
        return ""
    }

    func shortName(_ raw: String) -> String {
        if let paren = raw.range(of: " (") {
            return String(raw[..<paren.lowerBound])
        }
        return raw
    }

    @ViewBuilder
    func bannerButton(_ btn: BannerButton) -> some View {
        let tap = {
            if let url = btn.url {
                NSWorkspace.shared.open(url)
            }
            if btn.action == "dismiss" {
                updateManager.dismissCurrent()
            }
        }
        if btn.style == "primary" {
            Button(btn.label, action: tap)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        } else {
            Button(btn.label, action: tap)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    func badgeColor(for status: String) -> Color {
        switch status {
        case "investigating": return Color.red.opacity(0.8)
        case "identified":    return Color.orange
        case "monitoring":    return Color.blue
        case "resolved":      return Color.green
        default:              return Color.gray
        }
    }

    func componentLabel(_ status: String) -> String {
        switch status {
        case "degraded_performance": return "degraded"
        case "partial_outage":       return "partial outage"
        case "major_outage":         return "major outage"
        case "under_maintenance":    return "maintenance"
        default:                     return status
        }
    }

}
