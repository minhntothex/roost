// Roost: remembers window positions per display setup and puts them back when displays are plugged or unplugged.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

struct DisplayInfo {
    let uuid: String
    let name: String
    let bounds: CGRect // global, top-left origin: same coordinate space as the Accessibility API
}

struct SavedWindow: Codable, Equatable {
    let bundleID: String
    let title: String
    let windowID: CGWindowID? // stable for the window's lifetime: exact match while the app keeps running
    let index: Int            // window order within the app at save time
    let displayUUID: String
    let frame: CGRect         // relative to the top-left corner of its display
}

struct Layout: Codable, Equatable {
    var windows: [SavedWindow]
    var savedAt: Date
}

struct Store: Codable {
    var layouts: [String: Layout] = [:] // keyed by profileKey of the display setup
    var autoRestore = true
}

// MARK: - Pure logic (covered by selftest)

func profileKey(_ displays: [DisplayInfo]) -> String {
    displays.map(\.uuid).sorted().joined(separator: "+")
}

/// The display holding most of the window's area; nil if the window is off every display.
func bestDisplay(for frame: CGRect, in displays: [DisplayInfo]) -> DisplayInfo? {
    let scored = displays.map { d -> (DisplayInfo, CGFloat) in
        let i = d.bounds.intersection(frame)
        return (d, i.isNull ? 0 : i.width * i.height)
    }
    guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 > 0 else { return nil }
    return best.0
}

/// Pairs current windows with saved ones: same window ID first, then same title, the rest in saved order.
func match(_ saved: [SavedWindow], current: [(id: CGWindowID?, title: String)]) -> [SavedWindow?] {
    var pool = saved.sorted { $0.index < $1.index }
    var out = [SavedWindow?](repeating: nil, count: current.count)
    func take(_ i: Int, _ pred: (SavedWindow) -> Bool) {
        if out[i] == nil, let j = pool.firstIndex(where: pred) { out[i] = pool.remove(at: j) }
    }
    for (i, w) in current.enumerated() where w.id != nil { take(i) { $0.windowID == w.id } }
    for (i, w) in current.enumerated() where !w.title.isEmpty { take(i) { $0.title == w.title } }
    for i in out.indices where !pool.isEmpty { take(i) { _ in true } }
    return out
}

/// New save = visible windows + old records of windows that still exist but are not visible (on another Space),
/// so auto-save does not wipe them.
func merge(_ captured: [SavedWindow], into previous: [SavedWindow], alive: Set<CGWindowID>) -> [SavedWindow] {
    let seen = Set(captured.compactMap(\.windowID))
    return captured + previous.filter { w in w.windowID.map { alive.contains($0) && !seen.contains($0) } ?? false }
}

/// Position and display of each window (by window ID) only. Titles and order are ignored:
/// they change constantly with tab or focus switches without the layout changing.
func geometry(_ ws: [SavedWindow]) -> [CGWindowID: String] {
    Dictionary(ws.compactMap { w in w.windowID.map { ($0, "\(w.displayUUID)|\(w.frame)") } }, uniquingKeysWith: { a, _ in a })
}

// MARK: - Displays & Accessibility

func activeDisplays() -> [DisplayInfo] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    let names = Dictionary(NSScreen.screens.compactMap { s -> (CGDirectDisplayID, String)? in
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return (n.uint32Value, s.localizedName)
    }, uniquingKeysWith: { a, _ in a })
    return ids.prefix(Int(count)).compactMap { id in
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return DisplayInfo(uuid: CFUUIDCreateString(nil, uuid) as String,
                           name: names[id] ?? "Display \(id)", bounds: CGDisplayBounds(id))
    }
}

func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
    return value as? T
}

// Private Apple API, stable for years (Rectangle, Hammerspoon and yabai all use it)
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ el: AXUIElement, _ id: inout CGWindowID) -> AXError

func windowID(_ w: AXUIElement) -> CGWindowID? {
    var id: CGWindowID = 0
    return _AXUIElementGetWindow(w, &id) == .success ? id : nil
}

/// IDs of every existing window, other Spaces included (no Screen Recording permission needed: titles are not read).
func aliveWindowIDs() -> Set<CGWindowID> {
    let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    return Set(info.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
}

func frame(of w: AXUIElement) -> CGRect? {
    guard let p: AXValue = attr(w, kAXPositionAttribute), let s: AXValue = attr(w, kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

func setFrame(_ w: AXUIElement, _ r: CGRect) -> Bool {
    var origin = r.origin, size = r.size
    guard let p = AXValueCreate(.cgPoint, &origin), let s = AXValueCreate(.cgSize, &size) else { return false }
    // position twice: macOS clamps the window while its size does not yet fit the target display
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, s)
    return AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, p) == .success
}

func regularApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
}

func standardWindows(of app: AXUIElement) -> [AXUIElement] {
    let all: [AXUIElement] = attr(app, kAXWindowsAttribute) ?? []
    return all.filter {
        (attr($0, kAXSubroleAttribute) as String?) == kAXStandardWindowSubrole
            && (attr($0, kAXMinimizedAttribute) as Bool?) != true
            && (attr($0, "AXFullScreen") as Bool?) != true
    }
}

// shortcut: AX reads run on the main thread, so a hung app can freeze the menu ~1s per call; move to a background queue if it stutters
func captureLayout(_ displays: [DisplayInfo]) -> [SavedWindow] {
    regularApps().flatMap { app -> [SavedWindow] in
        let el = AXUIElementCreateApplication(app.processIdentifier)
        return standardWindows(of: el).enumerated().compactMap { i, w in
            guard let f = frame(of: w), let d = bestDisplay(for: f, in: displays) else { return nil }
            return SavedWindow(bundleID: app.bundleIdentifier!, title: attr(w, kAXTitleAttribute) ?? "", windowID: windowID(w),
                               index: i, displayUUID: d.uuid, frame: f.offsetBy(dx: -d.bounds.minX, dy: -d.bounds.minY))
        }
    }
}

func restoreLayout(_ saved: [SavedWindow], _ displays: [DisplayInfo]) -> Int {
    let origins = Dictionary(displays.map { ($0.uuid, $0.bounds.origin) }, uniquingKeysWith: { a, _ in a })
    let byApp = Dictionary(grouping: saved, by: \.bundleID)
    var moved = 0
    for app in regularApps() {
        guard let recs = byApp[app.bundleIdentifier!] else { continue }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        // Chrome/Electron ignore move requests while AXEnhancedUserInterface is on
        let enhanced = (attr(el, "AXEnhancedUserInterface") as Bool?) == true
        if enhanced { AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        let windows = standardWindows(of: el)
        let current = windows.map { (id: windowID($0), title: attr($0, kAXTitleAttribute) ?? "") }
        for (w, rec) in zip(windows, match(recs, current: current)) {
            guard let rec, let o = origins[rec.displayUUID] else { continue }
            if setFrame(w, rec.frame.offsetBy(dx: o.x, dy: o.y)) { moved += 1 }
        }
        if enhanced { AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }
    return moved
}

// MARK: - Logo (geometric lowercase r), drawn in code so the app icon and the menu bar icon share one source

let glyphBounds = CGRect(x: 14, y: 19, width: 36.5, height: 37) // the r's box in a 64×64 top-left space

/// Draws the r fitted and centered in `rect`; the context must have its y axis pointing down.
func drawGlyph(_ ctx: CGContext, in rect: CGRect, color: CGColor) {
    let s = min(rect.width / glyphBounds.width, rect.height / glyphBounds.height)
    ctx.saveGState()
    ctx.translateBy(x: rect.midX - glyphBounds.midX * s, y: rect.midY - glyphBounds.midY * s)
    ctx.scaleBy(x: s, y: s)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 14, y: 56))
    p.addLine(to: CGPoint(x: 14, y: 38))
    p.addArc(center: CGPoint(x: 32, y: 38), radius: 18, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: false)
    p.addLine(to: CGPoint(x: 32, y: 31))
    p.addArc(center: CGPoint(x: 32, y: 38), radius: 7, startAngle: 1.5 * .pi, endAngle: .pi, clockwise: true)
    p.addLine(to: CGPoint(x: 25, y: 56))
    p.closeSubpath()
    p.addEllipse(in: CGRect(x: 37.5, y: 19, width: 13, height: 13))
    ctx.addPath(p)
    ctx.setFillColor(color)
    ctx.fillPath()
    ctx.restoreGState()
}

func menuBarImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { r in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        drawGlyph(ctx, in: r.insetBy(dx: 1.5, dy: 1.5), color: NSColor.black.cgColor)
        return true
    }
    img.isTemplate = true // macOS recolors it for light and dark menu bars
    img.accessibilityDescription = "Roost"
    return img
}

/// Writes the PNGs for AppIcon.iconset: mint pastel #BFE6D3 background, deep moss #1F4D40 r,
/// on the macOS icon grid (824 px body inside a 1024 px canvas).
func makeIconset(at dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sizes = [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                 ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)]
    for (name, px) in sizes {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { throw CocoaError(.fileWriteUnknown) }
        ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        ctx.translateBy(x: 0, y: 1024)
        ctx.scaleBy(x: 1, y: -1) // y axis down, like the glyph
        ctx.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil))
        ctx.setFillColor(CGColor(srgbRed: 0xBF / 255, green: 0xE6 / 255, blue: 0xD3 / 255, alpha: 1))
        ctx.fillPath()
        drawGlyph(ctx, in: CGRect(x: 282, y: 282, width: 460, height: 460),
                  color: CGColor(srgbRed: 0x1F / 255, green: 0x4D / 255, blue: 0x40 / 255, alpha: 1))
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: dir.appendingPathComponent("icon_\(name).png"))
    }
}

/// Writes the README wordmark (the r logo followed by "oost") in light and dark variants.
func makeWordmarks(at dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let font = NSFont.systemFont(ofSize: 160, weight: .bold)
    let s = font.xHeight / 36           // the r's body (y 20...56) matches the x-height of "oost"
    let pad: CGFloat = 20, gap = 0.05 * font.pointSize, height: CGFloat = 170, baseline: CGFloat = 30
    let variants = [("wordmark-light.png", CGColor(srgbRed: 0x1F / 255, green: 0x4D / 255, blue: 0x40 / 255, alpha: 1),
                     CGColor(srgbRed: 0x16 / 255, green: 0x18 / 255, blue: 0x1D / 255, alpha: 1)),
                    ("wordmark-dark.png", CGColor(srgbRed: 0xBF / 255, green: 0xE6 / 255, blue: 0xD3 / 255, alpha: 1),
                     CGColor(gray: 1, alpha: 1))]
    for (name, glyphColor, textColor) in variants {
        let text = NSAttributedString(string: "oost", attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor])
        let line = CTLineCreateWithAttributedString(text)
        let textX = pad + glyphBounds.width * s + gap
        let width = Int((textX + CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + pad).rounded(.up))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: Int(height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { throw CocoaError(.fileWriteUnknown) }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1) // y down for the glyph; its bottom (y 56) sits on the text baseline
        drawGlyph(ctx, in: CGRect(x: pad, y: height - baseline - (56 - glyphBounds.minY) * s,
                                  width: glyphBounds.width * s, height: glyphBounds.height * s), color: glyphColor)
        ctx.restoreGState()
        ctx.textPosition = CGPoint(x: textX, y: baseline)
        CTLineDraw(line, ctx)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: dir.appendingPathComponent(name))
    }
}

// MARK: - Global hotkeys (Carbon: no extra permission needed)

var hotKeyActions: [UInt32: () -> Void] = [:]

func installHotKeyHandler() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var hk = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
        hotKeyActions[hk.id]?()
        return noErr
    }, 1, &spec, nil, nil)
}

/// Registers ⌃⌥ + key; false if another app already holds the combination.
func registerHotKey(id: UInt32, keyCode: Int, action: @escaping () -> Void) -> Bool {
    var ref: EventHotKeyRef?
    let hkID = EventHotKeyID(signature: OSType(0x524F_5354), id: id) // "ROST"
    guard RegisterEventHotKey(UInt32(keyCode), UInt32(optionKey | controlKey), hkID,
                              GetApplicationEventTarget(), 0, &ref) == noErr else { return false }
    hotKeyActions[id] = action
    return true
}

// MARK: - Storage

let storeURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Roost/layouts.json")

func loadStore() -> Store {
    guard let data = try? Data(contentsOf: storeURL) else { return Store() }
    if let s = try? JSONDecoder().decode(Store.self, from: data) { return s }
    try? data.write(to: storeURL.appendingPathExtension("bak")) // corrupt file: keep a copy before it gets overwritten
    return Store()
}

func saveStore(_ s: Store) throws {
    try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(s).write(to: storeURL, options: .atomic)
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    var store = loadStore()
    var pendingRestore: DispatchWorkItem?
    var autoSavePausedUntil = Date.distantPast
    var lastTick: (key: String, geometry: [CGWindowID: String])?
    var lastResult = ""
    var busyHotKeys: [String] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1) // a hung app cannot freeze the menu for more than 1s
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = menuBarImage()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        installHotKeyHandler()
        if !registerHotKey(id: 1, keyCode: kVK_ANSI_S, action: { [weak self] in self?.saveNow() }) { busyHotKeys.append("⌃⌥S") }
        if !registerHotKey(id: 2, keyCode: kVK_ANSI_R, action: { [weak self] in self?.restoreNow() }) { busyHotKeys.append("⌃⌥R") }
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.autoSaveTick() }
        timer.tolerance = 2
    }

    @objc func screensChanged() {
        // by the time this fires macOS has already moved windows: pause auto-save until restore is done (2s wait + 3s second pass + ~10s settle)
        autoSavePausedUntil = Date() + 15
        lastTick = nil
        pendingRestore?.cancel()
        guard store.autoRestore else { return }
        // fires several times per plug/unplug: wait for it to settle before restoring
        let work = DispatchWorkItem { [weak self] in
            self?.restore(manual: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.restore(manual: false) } // second pass for slow apps
        }
        pendingRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// Auto-saves once windows have not moved across two consecutive reads (10s apart),
    /// so a drag in progress or macOS shuffling windows is never saved.
    func autoSaveTick() {
        guard Date() >= autoSavePausedUntil, AXIsProcessTrusted() else { return }
        let displays = activeDisplays()
        let key = profileKey(displays)
        let windows = captureLayout(displays)
        let geo = geometry(windows)
        defer { lastTick = (key, geo) }
        guard !windows.isEmpty, let last = lastTick, last.key == key, last.geometry == geo else { return }
        persist(windows, key: key, onlyIfChanged: true)
    }

    @discardableResult
    func persist(_ captured: [SavedWindow], key: String, onlyIfChanged: Bool) -> Bool {
        let merged = merge(captured, into: store.layouts[key]?.windows ?? [], alive: aliveWindowIDs())
        if onlyIfChanged && merged == store.layouts[key]?.windows { return false }
        var next = store
        next.layouts[key] = Layout(windows: merged, savedAt: Date())
        do {
            try saveStore(next)
            store = next
            return true
        } catch {
            lastResult = "Could not save: \(error.localizedDescription)"
            return false
        }
    }

    @objc func saveNow() {
        guard trusted(openSettings: true) else { return }
        let displays = activeDisplays()
        let windows = captureLayout(displays)
        guard !windows.isEmpty else { lastResult = "No windows to save"; return }
        if persist(windows, key: profileKey(displays), onlyIfChanged: false) {
            lastResult = "Saved \(windows.count) windows at \(now())"
        }
    }

    @objc func restoreNow() { restore(manual: true) }

    func restore(manual: Bool) {
        guard trusted(openSettings: manual) else { return }
        let displays = activeDisplays()
        guard let layout = store.layouts[profileKey(displays)] else {
            if manual { lastResult = "No layout saved for this display setup" }
            return
        }
        lastResult = "Arranged \(restoreLayout(layout.windows, displays)) windows at \(now())"
    }

    @objc func toggleAutoRestore() {
        var next = store
        next.autoRestore.toggle()
        do { try saveStore(next); store = next } catch { lastResult = "Could not save: \(error.localizedDescription)" }
    }

    @objc func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            lastResult = "Could not change Launch at Login: \(error.localizedDescription)"
        }
        if service.status == .requiresApproval {
            lastResult = "Allow Roost in Login Items"
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func trusted(openSettings: Bool) -> Bool {
        if AXIsProcessTrusted() { return true }
        lastResult = "Accessibility permission needed"
        if openSettings { openAccessibility() }
        return false
    }

    func now(_ date: Date = Date()) -> String { date.formatted(date: .omitted, time: .shortened) }

    // rebuilt on every open so it always reflects the display setup, permission and Login Items state
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        @discardableResult func add(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.control, .option]
            item.target = self
            return item
        }
        let displays = activeDisplays()
        add("Displays: " + displays.map(\.name).joined(separator: " + "), nil)
        if let layout = store.layouts[profileKey(displays)] {
            add("Layout: \(layout.windows.count) windows · saved at \(now(layout.savedAt))", nil)
        } else {
            add("No layout saved for this display setup", nil)
        }
        if !lastResult.isEmpty { add(lastResult, nil) }
        if !AXIsProcessTrusted() { add("⚠ Accessibility permission missing (click to open)", #selector(openAccessibility)) }
        if !busyHotKeys.isEmpty { add("⚠ Shortcut taken by another app: " + busyHotKeys.joined(separator: ", "), nil) }
        menu.addItem(.separator())
        add("Save Layout Now", #selector(saveNow), key: "s")
        add("Arrange Windows Now", #selector(restoreNow), key: "r")
        add("Auto-Arrange on Display Change", #selector(toggleAutoRestore)).state = store.autoRestore ? .on : .off
        add("Launch at Login", #selector(toggleLaunchAtLogin)).state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Roost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }
}

// MARK: - Selftest: Roost --selftest

func selfTest() {
    let a = SavedWindow(bundleID: "x", title: "A", windowID: 1, index: 0, displayUUID: "d1", frame: CGRect(x: 10, y: 20, width: 100, height: 50))
    let b = SavedWindow(bundleID: "x", title: "B", windowID: 2, index: 1, displayUUID: "d2", frame: .zero)
    let byID = match([a, b], current: [(2, "A"), (1, "B")])
    precondition(byID[0]?.windowID == 2 && byID[1]?.windowID == 1, "window ID must beat title (Chrome tab renamed)")
    let swapped = match([a, b], current: [(nil, "B"), (nil, "A")])
    precondition(swapped[0]?.title == "B" && swapped[1]?.title == "A", "title match must beat order")
    let renamed = match([b, a], current: [(9, "X"), (nil, "Y"), (nil, "Z")])
    precondition(renamed[0]?.title == "A" && renamed[1]?.title == "B" && renamed[2] == nil, "fall back to saved order")
    let mixed = match([a, b], current: [(nil, "Y"), (nil, "A")])
    precondition(mixed[0]?.title == "B" && mixed[1]?.title == "A", "title matches first, then fallback")

    let otherSpace = SavedWindow(bundleID: "y", title: "C", windowID: 3, index: 0, displayUUID: "d1", frame: .zero)
    let closed = SavedWindow(bundleID: "y", title: "D", windowID: 4, index: 1, displayUUID: "d1", frame: .zero)
    let noID = SavedWindow(bundleID: "y", title: "E", windowID: nil, index: 2, displayUUID: "d1", frame: .zero)
    let merged = merge([a], into: [a, otherSpace, closed, noID], alive: [1, 3])
    precondition(merged.map(\.windowID) == [1, 3], "keep other-Space windows, drop closed ones and duplicates")

    let aRetitled = SavedWindow(bundleID: "x", title: "A (3)", windowID: 1, index: 1, displayUUID: "d1", frame: a.frame)
    let bFirst = SavedWindow(bundleID: "x", title: "B", windowID: 2, index: 0, displayUUID: "d2", frame: .zero)
    precondition(geometry([a, b]) == geometry([bFirst, aRetitled]), "title/order changes are not layout changes")
    let aMoved = SavedWindow(bundleID: "x", title: "A", windowID: 1, index: 0, displayUUID: "d1", frame: a.frame.offsetBy(dx: 5, dy: 0))
    precondition(geometry([a, b]) != geometry([aMoved, b]), "a moved window is a layout change")

    let d1 = DisplayInfo(uuid: "d1", name: "", bounds: CGRect(x: 0, y: 0, width: 1536, height: 960))
    let d2 = DisplayInfo(uuid: "d2", name: "", bounds: CGRect(x: 1536, y: -120, width: 1920, height: 1080))
    precondition(profileKey([d1, d2]) == profileKey([d2, d1]), "key must not depend on display order")
    precondition(bestDisplay(for: CGRect(x: 1400, y: 0, width: 800, height: 600), in: [d1, d2])?.uuid == "d2")
    precondition(bestDisplay(for: CGRect(x: 9000, y: 9000, width: 10, height: 10), in: [d1, d2]) == nil)
    let abs = CGRect(x: 1600, y: -100, width: 800, height: 600)
    let rel = abs.offsetBy(dx: -d2.bounds.minX, dy: -d2.bounds.minY)
    precondition(rel.origin == CGPoint(x: 64, y: 20) && rel.offsetBy(dx: d2.bounds.minX, dy: d2.bounds.minY) == abs)

    let store = Store(layouts: ["k": Layout(windows: [a, otherSpace], savedAt: Date(timeIntervalSince1970: 0))], autoRestore: false)
    let decoded = try! JSONDecoder().decode(Store.self, from: JSONEncoder().encode(store))
    precondition(decoded.layouts == store.layouts && decoded.autoRestore == false, "layout file round-trip")
    print("selftest OK")
}

let args = CommandLine.arguments
if args.contains("--selftest") { selfTest(); exit(0) }
if let i = args.firstIndex(of: "--make-iconset"), i + 1 < args.count {
    do { try makeIconset(at: URL(fileURLWithPath: args[i + 1])); exit(0) } catch { print("make-iconset: \(error)"); exit(1) }
}
if let i = args.firstIndex(of: "--make-wordmark"), i + 1 < args.count {
    do { try makeWordmarks(at: URL(fileURLWithPath: args[i + 1])); exit(0) } catch { print("make-wordmark: \(error)"); exit(1) }
}
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
