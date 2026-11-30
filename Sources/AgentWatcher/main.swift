import AgentWatcherCore
import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
  private let store = UsageStore()
  private var statusItem: NSStatusItem!
  private let popover = NSPopover()
  private var panel: NSHostingController<PanelView>!
  private var cancellables = Set<AnyCancellable>()
  private let updater = Updater()
  private lazy var settings = SettingsWindowController(store: store, updater: updater)
  private lazy var about = AboutWindowController(updater: updater)
  private weak var popoverAnchor: NSStatusBarButton?
  private var pinningPopover = false
  private var popoverFrameObservers: [NSObjectProtocol] = []
  /// Generation token so delayed pins from a previous open/close do not fire.
  private var pinGeneration = 0
  private var pendingPins: [DispatchWorkItem] = []
  /// While this is in the future, NSPopover's late `didMove` is forced back
  /// below the menu bar. The usual open is already correct; the miss is a
  /// flip a beat later, after SwiftUI publishes its real size.
  private var holdBelowUntil: Date?
  /// Same-click reopen: a transient popover dismisses on mouseDown, then the
  /// button action runs with `isShown == false`. Only that follow-up is
  /// swallowed — not the next click ~500 ms later.
  private var ignoreToggleUntil: Date?
  private var closingFromToggle = false
  private var statusItemMouseDownMonitor: Any?

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let button = statusItem.button {
      button.target = self
      button.action = #selector(statusItemClicked(_:))
      // mouseDown: same phase as NSPopover's click-outside dismiss.
      button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    }
    statusItemMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
      self?.armIgnoreIfClickInSlot()
      return event
    }

    popover.behavior = .transient
    popover.animates = false
    popover.delegate = self
    panel = NSHostingController(
      rootView: PanelView(
        store: store,
        updater: updater,
        onOpenSettings: { [weak self] in self?.openSettings() },
        onOpenAbout: { [weak self] in self?.openAbout() },
        onQuit: { NSApp.terminate(nil) }
      )
    )
    // The popover follows the SwiftUI content's size as it changes.
    panel.sizingOptions = [.preferredContentSize]
    popover.contentViewController = panel

    // objectWillChange fires before the new values land; read them a turn
    // later. The main queue (unlike RunLoop.main's default mode) also runs
    // while a menu is tracking, so the icon never lags behind.
    store.objectWillChange
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.updateIcon() }
      .store(in: &cancellables)

    // Windows reset on their own schedule; keep the icon honest between refreshes.
    Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.updateIcon() }
    }

    // The refresh timer stands still while the Mac sleeps. Catch up on wake,
    // once the network had a moment to come back.
    NSWorkspace.shared.notificationCenter
      .publisher(for: NSWorkspace.didWakeNotification)
      .delay(for: .seconds(5), scheduler: DispatchQueue.main)
      .sink { [weak self] _ in self?.store.refreshIfStale() }
      .store(in: &cancellables)

    updateIcon()
    store.start()

    // Don't swap the app out from under an open panel or a menu.
    updater.isBusy = { [weak self] in self?.popover.isShown ?? false }
    updater.onWillRelaunch = { NSApp.terminate(nil) }
    updater.start()
  }

  private func updateIcon() {
    guard let button = statusItem.button else { return }
    let remaining = store.iconRemaining
    button.image = StatusIcon.image(remaining: remaining, alert: store.alertColor, critical: store.alertLevel == .critical, exhausted: store.iconExhausted)
    button.toolTip = tooltip()
  }

  private func tooltip() -> String {
    guard !store.usages.isEmpty else { return "Agent Watcher" }
    return store.usages.map { usage in
      let line = usage.tooltipLine()
      return store.pinnedProviderID == usage.id ? "\(line) (menu bar)" : line
    }.joined(separator: "\n")
  }

  @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
    if NSApp.currentEvent?.type == .rightMouseDown {
      showMenu()
    } else {
      togglePopover(sender)
    }
  }

  private func togglePopover(_ sender: NSStatusBarButton) {
    if popover.isShown {
      // This click is the close. Do not keep the swallow armed for the next one.
      closingFromToggle = true
      ignoreToggleUntil = nil
      popover.performClose(sender)
      return
    }
    if let until = ignoreToggleUntil, Date() < until {
      ignoreToggleUntil = nil
      return
    }
    showPopover(below: sender)
  }

  /// Opens the panel under the icon. NSPopover still sometimes picks the
  /// wrong edge (above the menu bar) a beat after show — SwiftUI's size is
  /// late, then AppKit re-anchors and flips. Measure, show against a 1-pt
  /// strip at the button's bottom, then hold the window below the menu bar
  /// until those layout passes finish.
  private func showPopover(below button: NSStatusBarButton) {
    NSApp.activate()
    panel.view.layoutSubtreeIfNeeded()
    let size = panel.view.fittingSize
    if size.width > 0, size.height > 0 { popover.contentSize = size }
    popoverAnchor = button
    // Whole button, not a 1-pt strip: transient popover treats clicks on the
    // positioning view as inside. The horseshoe does not fill the slot.
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    holdPopoverBelow()
  }

  func popoverDidShow(_ notification: Notification) {
    observePopoverFrame()
    holdPopoverBelow()
  }

  func popoverDidClose(_ notification: Notification) {
    stopHoldingPopover()
    popoverFrameObservers.forEach { NotificationCenter.default.removeObserver($0) }
    popoverFrameObservers = []
    pinningPopover = false
    if closingFromToggle {
      closingFromToggle = false
      ignoreToggleUntil = nil
      return
    }
    // Click-outside dismissed the panel; the button action may still fire.
    if statusItemSlotContainsMouse() {
      ignoreToggleUntil = Date().addingTimeInterval(0.12)
    }
  }

  private func armIgnoreIfClickInSlot() {
    guard popover.isShown, !closingFromToggle, statusItemSlotContainsMouse() else { return }
    ignoreToggleUntil = Date().addingTimeInterval(0.12)
  }

  /// The whole status-item window, in screen coordinates — not the painted
  /// glyph and not a convert through the button, which misses the padding.
  private func statusItemSlotContainsMouse() -> Bool {
    guard let window = statusItem.button?.window else { return false }
    return window.frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
  }

  private func observePopoverFrame() {
    popoverFrameObservers.forEach { NotificationCenter.default.removeObserver($0) }
    popoverFrameObservers = []
    guard let window = popover.contentViewController?.view.window else { return }
    let onResize: @Sendable (Notification) -> Void = { [weak self] _ in
      Task { @MainActor in self?.holdPopoverBelow() }
    }
    // didMove is only honored while `holdBelowUntil` is in the future, so
    // NSPopover's late flip is undone without a permanent tug-of-war.
    let onMove: @Sendable (Notification) -> Void = { [weak self] _ in
      Task { @MainActor in
        guard let self, let until = self.holdBelowUntil, Date() < until else { return }
        self.pinPopoverBelowMenuBar()
      }
    }
    popoverFrameObservers = [
      NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main, using: onResize),
      NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main, using: onMove),
    ]
  }

  private func stopHoldingPopover() {
    pinGeneration += 1
    pendingPins.forEach { $0.cancel() }
    pendingPins = []
    holdBelowUntil = nil
  }

  private func holdPopoverBelow() {
    pinGeneration += 1
    let generation = pinGeneration
    pendingPins.forEach { $0.cancel() }
    pendingPins = []
    holdBelowUntil = Date().addingTimeInterval(0.45)
    pinPopoverBelowMenuBar()
    for delay in [0.0, 1.0 / 30.0, 0.08, 0.16, 0.3, 0.45] {
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.pinGeneration == generation, self.popover.isShown else { return }
        self.pinPopoverBelowMenuBar()
      }
      pendingPins.append(work)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }

  private func pinPopoverBelowMenuBar() {
    guard !pinningPopover, popover.isShown,
          let button = popoverAnchor ?? statusItem.button,
          let window = popover.contentViewController?.view.window,
          let buttonWindow = button.window else { return }
    let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
    let probe = NSPoint(x: buttonFrame.midX, y: buttonFrame.minY - 1)
    let screen = NSScreen.screens.first { $0.frame.contains(probe) }
      ?? buttonWindow.screen ?? window.screen ?? NSScreen.main
    let visible = screen?.visibleFrame ?? window.frame
    let current = window.frame
    let ceiling = min(buttonFrame.minY, visible.maxY)
    let misplaced = current.maxY > ceiling + 1 || current.minY >= buttonFrame.minY - 1
    let holding = holdBelowUntil.map { Date() < $0 } ?? false
    guard misplaced || holding else { return }

    var frame = current
    // Keep NSPopover's X so the arrow still points at the icon.
    frame.origin.y = ceiling - frame.height
    if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
    if frame.minX < visible.minX { frame.origin.x = visible.minX }
    if frame.minY < visible.minY { frame.origin.y = visible.minY }
    if frame.maxY > ceiling { frame.origin.y = ceiling - frame.height }
    guard abs(current.origin.x - frame.origin.x) > 0.5
            || abs(current.origin.y - frame.origin.y) > 0.5 else { return }
    pinningPopover = true
    window.setFrameOrigin(frame.origin)
    DispatchQueue.main.async { [weak self] in self?.pinningPopover = false }
  }

  private func showMenu() {
    let menu = NSMenu()
    menu.addItem(withTitle: "Refresh", action: #selector(refreshNow), keyEquivalent: "r").target = self
    menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
    menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
    menu.addItem(withTitle: "About Agent Watcher", action: #selector(openAbout), keyEquivalent: "").target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  @objc private func refreshNow() { store.refresh() }

  @objc private func checkForUpdates() {
    updater.check()
    openAbout()
  }

  @objc private func openAbout() {
    popover.performClose(nil)
    about.show()
  }

  @objc private func openSettings() {
    popover.performClose(nil)
    settings.show()
  }
}

// `AgentWatcher --dump` prints what the panel would show and exits.
if CommandLine.arguments.contains("--dump") {
  let done = DispatchSemaphore(value: 0)
  Task.detached {
    for provider in UsageStore.allProviders where provider.isInstalled() {
      let usage = await provider.fetch()
      print("\(usage.name) [\(usage.plan ?? "-")]\(usage.message.map { " ! \($0)" } ?? "")")
      for limit in usage.limits {
        print("  \(limit.title): \(limit.percentLeftText()) left, resets \(limit.resetsAt.map { "\($0)" } ?? "-")")
      }
    }
    done.signal()
  }
  done.wait()
  exit(0)
}

// `AgentWatcher --icons <dir>` renders the tray / warning / critical glyphs.
if let flag = CommandLine.arguments.firstIndex(of: "--icons") {
  let dir = URL(fileURLWithPath: CommandLine.arguments.count > flag + 1 ? CommandLine.arguments[flag + 1] : ".")
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  MainActor.assumeIsolated {
    // Each glyph on a light and a dark menu bar, as the menu bar would show it.
    func write(_ image: NSImage, _ name: String) {
      for (suffix, appearance, bar) in [
        ("light", NSAppearance.Name.aqua, NSColor(white: 0.93, alpha: 1)),
        ("dark", NSAppearance.Name.darkAqua, NSColor(white: 0.12, alpha: 1)),
      ] {
        let rep = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96, bitsPerSample: 8, samplesPerPixel: 4,
          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
          bar.setFill()
          NSRect(x: 0, y: 0, width: 96, height: 96).fill()
          let rect = NSRect(x: 12, y: 12, width: 72, height: 72)
          if image.isTemplate {
            // What the menu bar does with a template: its alpha, in the bar's foreground.
            let ink = StatusIcon.foreground()
            NSImage(size: rect.size, flipped: false) { r in
              image.draw(in: r)
              ink.set()
              r.fill(using: .sourceAtop)
              return true
            }.draw(in: rect)
          } else {
            image.draw(in: rect)
          }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { continue }
        try? png.write(to: dir.appendingPathComponent("\(name)-\(suffix).png"))
      }
    }
    write(StatusIcon.image(remaining: 0.55, alert: nil), "icon-tray")
    write(StatusIcon.image(remaining: 0.18, alert: Alert.orange), "icon-warning")
    write(StatusIcon.image(remaining: 0.06, alert: Alert.red, critical: true), "icon-critical")
    write(StatusIcon.image(remaining: 0, alert: Alert.red, critical: true, exhausted: true), "icon-exhausted")
  }
  exit(0)
}

// `AgentWatcher --snapshot <dir>` renders the panel and the icon to PNGs.
if let flag = CommandLine.arguments.firstIndex(of: "--snapshot") {
  let dir = URL(fileURLWithPath: CommandLine.arguments.count > flag + 1 ? CommandLine.arguments[flag + 1] : ".")
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  MainActor.assumeIsolated {
    // A debug render must not overwrite the app's cache of last known values.
    let store = UsageStore(cacheURL: nil)
    store.refresh()
    while store.isRefreshing || store.lastRefresh == nil {
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    func write(_ image: NSImage?, _ name: String) {
      guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:]) else { return }
      try? png.write(to: dir.appendingPathComponent(name))
    }
    for scheme in [ColorScheme.light, .dark] {
      let renderer = ImageRenderer(content: PanelView(store: store, updater: Updater(), onOpenSettings: {}, onQuit: {})
        .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.96))
        .environment(\.colorScheme, scheme))
      renderer.scale = 2
      write(renderer.nsImage, "panel-\(scheme == .dark ? "dark" : "light").png")
    }
    let about = ImageRenderer(content: AboutView(updater: Updater()).background(Color(white: 0.96)))
    about.scale = 2
    write(about.nsImage, "about.png")
    let remaining = store.iconRemaining
    let icon = StatusIcon.image(
      remaining: remaining,
      alert: store.alertColor,
      critical: store.alertLevel == .critical,
      exhausted: store.iconExhausted
    )
    let big = NSImage(size: NSSize(width: 72, height: 72), flipped: false) { rect in
      icon.draw(in: rect); return true
    }
    write(big, "icon.png")
  }
  exit(0)
}

/// Screenshot of one of our own windows as the window server draws it, so
/// Liquid Glass and vibrancy show (an offscreen render has neither).
@MainActor func captureWindow(_ window: NSWindow?, to url: URL) {
  guard let window else { return }
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  process.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", url.path]
  try? process.run()
  process.waitUntilExit()
}

/// Screenshot of the screen area a window covers, with whatever is behind
/// it. A capture of the window alone (`-l`) has no backdrop, so glass and
/// blur come out as flat gray and cannot be judged.
@MainActor func captureArea(of window: NSWindow?, to url: URL, margin: CGFloat = 24) {
  guard let window, let screen = window.screen ?? NSScreen.main else { return }
  let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
  let frame = window.frame.insetBy(dx: -margin, dy: -margin)
  let rect = "\(Int(frame.minX)),\(Int(top - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
  process.arguments = ["-x", "-R", rect, url.path]
  try? process.run()
  process.waitUntilExit()
}

@MainActor func settle(_ seconds: TimeInterval) {
  RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

// `AgentWatcher --settings-snapshot <dir>` screenshots each settings tab.
// `AgentWatcher --show-settings <tab> <file>` opens one tab for a few seconds
// and writes its window number to <file>, for a capture taken from outside
// (launched with `open`, the app may come to the front; a capture made by the
// app itself would need its own screen-recording permission).
if let flag = CommandLine.arguments.firstIndex(where: { $0 == "--settings-snapshot" || $0 == "--show-settings" }) {
  let showOnly = CommandLine.arguments[flag] == "--show-settings"
  let args = Array(CommandLine.arguments.dropFirst(flag + 1))
  MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let settings = SettingsWindowController(store: UsageStore(cacheURL: nil), updater: Updater())
    settings.show()
    app.activate(ignoringOtherApps: true)
    if showOnly {
      settings.select(SettingsTab(rawValue: args.first ?? "") ?? .general)
      let window = settings.makeWindow()
      if args.count > 1 {
        try? "\(window.windowNumber)".write(toFile: args[1], atomically: true, encoding: .utf8)
        settle(6)
      } else {
        // Without a file it is for a person to look at: stay until closed.
        while window.isVisible { settle(0.2) }
      }
    } else {
      let dir = URL(fileURLWithPath: args.first ?? ".")
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      for tab in SettingsTab.allCases {
        settings.select(tab)
        settle(0.8)
        captureWindow(settings.makeWindow(), to: dir.appendingPathComponent("settings-\(tab.rawValue).png"))
      }
    }
  }
  exit(0)
}

// `AgentWatcher --panel-snapshot <dir>` opens the real popover under a
// status item, with live data, and screenshots the screen area it covers (so
// the material over what is behind it shows).
if let flag = CommandLine.arguments.firstIndex(of: "--panel-snapshot") {
  let dir = URL(fileURLWithPath: CommandLine.arguments.count > flag + 1 ? CommandLine.arguments[flag + 1] : ".")
  try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let store = UsageStore(cacheURL: nil)
    store.refresh()
    while store.isRefreshing || store.lastRefresh == nil { settle(0.1) }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = StatusIcon.image(remaining: store.iconRemaining, alert: store.alertColor,
                                          critical: store.alertLevel == .critical, exhausted: store.iconExhausted)
    let popover = NSPopover()
    popover.animates = false
    let panel = NSHostingController(rootView: PanelView(store: store, updater: Updater(), onOpenSettings: {}, onQuit: {}))
    panel.sizingOptions = [.preferredContentSize]
    popover.contentViewController = panel
    settle(0.3)
    guard let button = item.button else { exit(1) }
    NSApp.activate()
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    settle(1.5)
    captureArea(of: panel.view.window, to: dir.appendingPathComponent("panel.png"), margin: 40)
    popover.close()
    NSStatusBar.system.removeStatusItem(item)
  }
  exit(0)
}

MainActor.assumeIsolated {
  let app = NSApplication.shared
  let delegate = AppDelegate()
  app.delegate = delegate
  app.setActivationPolicy(.accessory)
  app.run()
}
