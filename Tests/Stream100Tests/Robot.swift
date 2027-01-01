import AppKit
import SwiftUI
import XCTest

/// Opens a view in a window out of sight and uses it as a person would, through what the app tells screen readers:
/// a control without a name there is a control the robot cannot find either.
/// It works inside the test itself, so it needs no permission, and it never touches the mouse, the keyboard or what is on the screen.
@MainActor final class Robot {
    struct Item { let it: NSObject, role: String, name: String, value: String, depth: Int }
    let window: NSWindow
    /// Says that it is the window in use, without taking that from the app the person is in: macOS ignores the first click on any other window.
    private final class InUse: NSWindow { override var isKeyWindow: Bool { true } }

    /// `toolbar` only for a view that has one: macOS 15 closes the app when a view with tabs gets one this way.
    init(_ view: some View, width: Double = 1120, height: Double = 1000, toolbar: Bool = false) {
        _ = Menus.stayClosed
        UserDefaults.standard.register(defaults: ["NSWindowResizeTime": 0.001, "NSAutomaticWindowAnimationsEnabled": false])   // a question slides down for seconds on a slow Mac
        NSApplication.shared.setActivationPolicy(.prohibited)
        // SwiftUI only describes its views when someone is listening, such as VoiceOver.
        for k in ["AXEnhancedUserInterface", "AXManualAccessibility"] { (NSApp as NSObject).perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: k) }
        window = InUse(contentRect: NSRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view); if toolbar { host.sceneBridgingOptions = [.toolbars] }
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
    }
    func close() { window.attachedSheet.map(window.endSheet); window.close(); window.contentView = nil }

    // MARK: looking
    private static func get(_ o: NSObject, _ k: String) -> Any? {
        if o.responds(to: NSSelectorFromString("accessibility" + k)) { return o.value(forKey: "accessibility" + k) }
        let old = NSSelectorFromString("accessibilityAttributeValue:")   // the rows of a list only answer in the old way
        return o.responds(to: old) ? o.perform(old, with: k == "Label" ? "AXDescription" : "AX" + k)?.takeUnretainedValue() : nil
    }
    private static func text(_ v: Any?) -> String { (v as? String) ?? (v as? NSAttributedString)?.string ?? (v as? NSNumber)?.stringValue ?? "" }
    /// Everything in the window, in its toolbar and in the question open on top of it, from top to bottom.
    var items: [Item] {
        var out: [Item] = []
        func walk(_ o: Any, _ d: Int) {
            guard d < 40, let o = o as? NSObject else { return }
            let names = [Self.text(Self.get(o, "Label")), Self.text(Self.get(o, "Title")), Self.text((Self.get(o, "TitleUIElement") as? NSObject).flatMap { Self.get($0, "Value") })]
            out.append(Item(it: o, role: Self.text(Self.get(o, "Role")), name: names.first { !$0.isEmpty } ?? "", value: Self.text(Self.get(o, "Value")), depth: d))
            for c in Self.get(o, "Children") as? [Any] ?? [] { walk(c, d + 1) }
        }
        walk(window.contentView!, 0)
        for i in window.toolbar?.items ?? [] { if let v = i.view { walk(v, 1) } }
        if let s = window.attachedSheet?.contentView { walk(s, 0) }
        return out
    }
    var dump: String { items.map { String(repeating: " ", count: $0.depth) + "\(type(of: $0.it)) \($0.role) “\($0.name)” = \($0.value)" }.joined(separator: "\n") }
    /// Whether this is written somewhere, alone or inside a sentence.
    func shows(_ text: String) -> Bool { items.contains { $0.name.contains(text) || $0.value.contains(text) } }
    func has(_ name: String) -> Bool { items.contains { $0.name == name } }
    func value(_ name: String) -> String? {
        let all = items; guard let i = all.firstIndex(where: { $0.name == name }) else { return nil }
        // Text that can be selected comes inside another one, which macOS does not keep up to date.
        return all[i].role == "AXStaticText" && i + 1 < all.count && all[i + 1].depth > all[i].depth ? all[i + 1].value : all[i].value
    }
    /// Waits for SwiftUI to draw what changed: until the main thread has nothing left to do, however slow the Mac is.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(40))
        for _ in 0..<2 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let once = Once(done)
                CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in once.go() }, .commonModes)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { once.go() }   // something that never stops moving
            }
        }
    }
    /// Waits for the control to be there.
    private func find(_ name: String, _ roles: [String], _ line: UInt, _ file: StaticString) async -> NSObject? {
        for _ in 0..<50 { if let i = items.first(where: { $0.name == name && roles.contains($0.role) }) { return i.it }; await settle() }
        XCTFail("no \(roles[0]) called “\(name)” in:\n" + items.filter { !$0.name.isEmpty || !$0.value.isEmpty }.map { "\($0.role) “\($0.name)” = \($0.value.prefix(60))" }.joined(separator: "\n"), file: file, line: line); return nil
    }

    // MARK: using
    func press(_ name: String, line: UInt = #line, file: StaticString = #filePath) async {
        if let i = await find(name, ["AXButton", "AXCheckBox", "AXSwitch", "AXRadioButton", "AXGroup", "AXCell"], line, file) { _ = i.perform(NSSelectorFromString("accessibilityPerformPress")); await settle() }
    }
    func slide(_ name: String, to v: Double, in range: ClosedRange<Double> = 0...1, line: UInt = #line, file: StaticString = #filePath) async {
        guard let i = await find(name, ["AXSlider"], line, file) else { return }
        // Until macOS 26 a slider is a control of its own, always from 0 to 1, which takes a value from outside without telling the app.
        let all = window.contentView.map(sliders) ?? [], at = i.value(forKey: "accessibilityFrame") as? NSRect ?? .zero
        if let s = all.first(where: { window.convertToScreen($0.convert($0.bounds, to: nil)).intersects(at) }) { s.doubleValue = (v - range.lowerBound) / (range.upperBound - range.lowerBound); s.sendAction(s.action, to: s.target) }
        else { i.setValue(v as NSNumber, forKey: "accessibilityValue") }
        await settle()
    }
    private func sliders(_ v: NSView) -> [NSSlider] { (v as? NSSlider).map { [$0] } ?? v.subviews.flatMap(sliders) }
    /// Replaces what is in the field, as typing does.
    func write(_ text: String, in name: String, line: UInt = #line, file: StaticString = #filePath) async {
        guard let i = await find(name, ["AXTextField", "AXSecureTextField"], line, file), let field = ((i as? NSCell)?.controlView ?? i) as? NSTextField else { return XCTFail("not a field: \(name)", file: file, line: line) }
        window.makeFirstResponder(field); let editor = field.currentEditor() as? NSTextView; editor?.selectAll(nil); editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); await settle(); window.makeFirstResponder(nil); await settle()
    }
    func paint(_ name: String, _ color: NSColor, line: UInt = #line, file: StaticString = #filePath) async { if let w = await find(name, ["AXColorWell"], line, file) as? NSColorWell { w.color = color; w.sendAction(w.action, to: w.target); await settle() } }
    /// What a menu or a picker offers.
    func menu(_ name: String, line: UInt = #line, file: StaticString = #filePath) async -> NSMenu? {
        guard let i = await find(name, ["AXMenuButton", "AXPopUpButton"], line, file) else { return nil }
        Menus.opened = nil; _ = i.perform(NSSelectorFromString("accessibilityPerformPress"))
        for _ in 0..<50 where Menus.opened == nil { await settle() }
        guard let m = Menus.opened else { XCTFail("“\(name)” did not open", file: file, line: line); return nil }
        m.delegate?.menuNeedsUpdate?(m); m.update(); return m
    }
    /// The titles in the menu, with "" for the lines between them. Until macOS 26 the first item is the button itself, without a title.
    func offers(_ name: String, line: UInt = #line, file: StaticString = #filePath) async -> [String]? {
        guard let all = await menu(name, line: line, file: file)?.items else { return nil }
        return all.map(\.title).drop { $0.isEmpty }.map { $0 }
    }
    func choose(_ item: String, in name: String, line: UInt = #line, file: StaticString = #filePath) async {
        guard let m = await menu(name, line: line, file: file) else { return }
        guard let n = m.items.firstIndex(where: { $0.title == item }) else { return XCTFail("“\(name)” offers only \(m.items.map(\.title))", file: file, line: line) }
        m.performActionForItem(at: n); await settle()
    }
    /// A key of the keyboard: first for who follows the keys of the whole app, then for what is selected in the window.
    func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) async {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        NSApp.sendEvent(e); window.sendEvent(e); await settle()
    }
    private func place(_ name: String) -> NSPoint? { (items.first { $0.name == name && $0.role == "AXButton" }?.it.value(forKey: "accessibilityFrame") as? NSRect).map { window.convertPoint(fromScreen: NSPoint(x: $0.midX, y: $0.midY)) } }
    /// With the mouse, which takes another path in SwiftUI.
    func tap(_ name: String, line: UInt = #line, file: StaticString = #filePath) async {
        guard let p = place(name) else { return XCTFail("no “\(name)”", file: file, line: line) }
        let e = [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { NSEvent.mouseEvent(with: $0, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
        for x in e { window.sendEvent(x) }
        await settle()
    }
    /// Lets go of this text on top of something.
    func drop(_ text: String, on name: String, line: UInt = #line, file: StaticString = #filePath) async {
        guard let p = place(name) else { return XCTFail("no “\(name)”", file: file, line: line) }
        func target(_ v: NSView) -> NSView? { v.subviews.lazy.compactMap(target).first ?? ("\(Swift.type(of: v))".contains("DraggingDestination") && v.convert(v.bounds, to: nil).contains(p) ? v : nil) }
        guard let v = target(window.contentView!) else { return XCTFail("nothing can be dropped on “\(name)”", file: file, line: line) }
        let d = Drag(text, p, window); _ = v.draggingEntered(d); _ = v.draggingUpdated(d); if v.prepareForDragOperation(d) { _ = v.performDragOperation(d); v.concludeDragOperation(d) }; await settle()
    }
    /// How many points of the window have a color like this one.
    func points(_ like: (_ r: Double, _ g: Double, _ b: Double) -> Bool) -> Int {
        let v = window.contentView!; guard let b = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return 0 }; v.cacheDisplay(in: v.bounds, to: b); var n = 0
        for y in stride(from: 0, to: b.pixelsHigh, by: 2) { for x in stride(from: 0, to: b.pixelsWide, by: 2) { if let c = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), like(c.redComponent, c.greenComponent, c.blueComponent) { n += 1 } } }; return n
    }
    enum Arrow: UInt16 { case left = 123, right, down, up }
    func arrow(_ a: Arrow) async { await key(a.rawValue, String(UnicodeScalar([NSLeftArrowFunctionKey, NSRightArrowFunctionKey, NSDownArrowFunctionKey, NSUpArrowFunctionKey][Int(a.rawValue) - 123])!), [.numericPad, .function]) }
    func click() async { NSApp.sendEvent(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!); await settle() }
}

/// Goes on only the first time. Used on the main thread only.
private final class Once: @unchecked Sendable {
    private var done: CheckedContinuation<Void, Never>?
    init(_ c: CheckedContinuation<Void, Never>) { done = c }
    func go() { done?.resume(); done = nil }
}

/// Menus are kept instead of shown: an open one would stop the test and cover the screen of whoever runs it.
enum Menus {
    nonisolated(unsafe) static var opened: NSMenu?
    static let stayClosed: Void = {
        var n: UInt32 = 0; guard let impl = NSClassFromString("NSCocoaMenuImpl"), let all = class_copyMethodList(impl, &n) else { return }
        for m in UnsafeBufferPointer(start: all, count: Int(n)) where NSStringFromSelector(method_getName(m)).hasPrefix("popUpMenu:") {
            let keep: @convention(block) (AnyObject, NSMenu) -> Bool = { _, menu in opened = menu; return true }
            method_setImplementation(m, imp_implementationWithBlock(keep))
        }
        free(all)
    }()
}

/// Something being dragged from the same app.
final class Drag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName(), draggingLocation: NSPoint, draggingDestinationWindow: NSWindow?
    init(_ text: String, _ p: NSPoint, _ w: NSWindow) { draggingLocation = p; draggingDestinationWindow = w; super.init(); draggingPasteboard.clearContents(); draggingPasteboard.setString(text, forType: .string) }
    deinit { draggingPasteboard.releaseGlobally() }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .move] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to p: NSPoint) {}
    var draggingFormation = NSDraggingFormation.default, animatesToDestination = false, numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
