import AppKit
import ApplicationServices
import Carbon
import Foundation

// A small macOS accessibility bridge. It never connects to Chrome's debugging interface; 
//actions are macOS mouse/keyboard events or accessibility presses.
public typealias NodeSink = @convention(c) (
    UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>,
    UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>
) -> Bool

@_cdecl("ktx_command")
public func ktxCommand(_ pid: Int32, _ command: UnsafePointer<CChar>,
                _ path: UnsafePointer<CChar>, _ role: UnsafePointer<CChar>,
                _ title: UnsafePointer<CChar>, _ input: UnsafePointer<UInt8>, _ length: Int,
                _ cancelled: @escaping @convention(c) () -> Bool,
                _ emit: NodeSink, _ report: @convention(c) (UnsafePointer<CChar>) -> Void) -> Int32 {
    autoreleasepool {
        guard AXIsProcessTrusted() else { return 3 }
        guard let runningApp = NSRunningApplication(processIdentifier: pid) else { return 4 }
        let browser = Browser(runningApp: runningApp, app: AXUIElementCreateApplication(pid),
                              cancelled: cancelled)
        do {
            return try browser.run(String(cString: command), String(cString: path),
                                   String(cString: role), String(cString: title),
                                   UnsafeBufferPointer(start: input, count: length), emit)
        } catch {
            report(String(describing: error))
            return 1
        }
    }
}

private struct Browser {
let runningApp: NSRunningApplication
let app: AXUIElement
let cancelled: @convention(c) () -> Bool

// An in-flight OS call may return after the Python caller timed out.
func checkCancellation() throws {
    if cancelled() { throw CancellationError() }
}

func stringValue(_ raw: CFTypeRef?) -> String {
    guard let raw, CFGetTypeID(raw) != AXUIElementGetTypeID(),
          CFGetTypeID(raw) != CFNullGetTypeID() else { return "" }
    // Batched reads report a missing attribute as an error value in the result.
    if CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetType(raw as! AXValue) == .axError {
        return ""
    }
    return "\(raw)"
}

func attribute(_ element: AXUIElement, _ name: String) -> String {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return "" }
    return stringValue(raw)
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw) == .success else {
        return []
    }
    return raw as? [AXUIElement] ?? []
}

func firstWindow() -> AXUIElement? {
    var focused: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
       let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
        return focused as! AXUIElement
    }
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success else {
        return nil
    }
    return (raw as? [AXUIElement])?.first
}

// Chrome stops updating a minimized page, and a page reloaded while minimized
// leaves the accessibility tree. Restoring the window does not activate Chrome.
func restoreIfMinimized(_ window: AXUIElement) {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == CFBooleanGetTypeID(),
          CFBooleanGetValue(raw as! CFBoolean) else { return }
    _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
}

func isChromeFrontmost() -> Bool {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == CFBooleanGetTypeID() else { return false }
    return CFBooleanGetValue((raw as! CFBoolean))
}

func activate(fast: Bool = false) throws {
    guard let window = firstWindow() else { throw NSError(domain: "Chrome window closed", code: 4) }
    try checkCancellation()
    _ = runningApp.activate(options: [])
    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    let deadline = Date().addingTimeInterval(fast ? 1.5 : 3)
    var lastAttempt = Date()
    while !isChromeFrontmost() {
        guard Date() < deadline else {
            throw NSError(domain: "Chrome window did not become active", code: 11)
        }
        if Date().timeIntervalSince(lastAttempt) >= 0.2 {
            try checkCancellation()
            _ = runningApp.activate(options: [])
            // macOS 14+ may ignore activation requests from background processes.
            _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            lastAttempt = Date()
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    if !fast { Thread.sleep(forTimeInterval: 0.2) }
}

// Keyboard events go to the frontmost app. Stop rather than type into another app.
func requireFrontmost() throws {
    guard isChromeFrontmost() else {
        throw NSError(domain: "Chrome lost focus before keyboard input", code: 15)
    }
    try checkCancellation()
}

func key(_ code: CGKeyCode, command: Bool = false, shift: Bool = false,
         pause: TimeInterval = 0.1) throws {
    try requireFrontmost()
    var flags: CGEventFlags = []
    if command { flags.insert(.maskCommand) }
    if shift { flags.insert(.maskShift) }
    for down in [true, false] {
        if let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) {
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }
    Thread.sleep(forTimeInterval: pause)
}

func typeText(_ text: String) throws {
    // Virtual key codes are US keyboard positions. Select an ASCII layout so
    // the user's Korean input mode cannot change the entered credentials.
    let originalSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
    let asciiSource = TISCopyCurrentASCIICapableKeyboardInputSource().takeRetainedValue()
    let changedSource = !CFEqual(originalSource, asciiSource)
    if changedSource {
        let result = TISSelectInputSource(asciiSource)
        guard result == noErr else {
            throw NSError(domain: "Could not select ASCII keyboard input", code: Int(result))
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    defer {
        if changedSource { _ = TISSelectInputSource(originalSource) }
    }
    let base = Array("abcdefghijklmnopqrstuvwxyz1234567890-=[]\\;',./`")
    let shifted = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()_+{}|:\"<>?~")
    let codes: [CGKeyCode] = [
        0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
        45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
        18, 19, 20, 21, 23, 22, 26, 28, 25, 29,
        27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50,
    ]
    for character in text {
        if let index = base.firstIndex(of: character) {
            try key(codes[index], pause: 0.035)
            continue
        }
        if let index = shifted.firstIndex(of: character) {
            try key(codes[index], shift: true, pause: 0.035)
            continue
        }
        try requireFrontmost()
        let units = Array(String(character).utf16)
        units.withUnsafeBufferPointer { buffer in
            guard let pointer = buffer.baseAddress else { return }
            for down in [true, false] {
                if let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) {
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: pointer)
                    event.post(tap: .cghidEventTap)
                }
            }
        }
        Thread.sleep(forTimeInterval: 0.035)
    }
}

func pasteText(_ text: String) throws {
    let board = NSPasteboard.general
    let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
        let copy = NSPasteboardItem()
        for type in item.types {
            if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
    }
    defer {
        board.clearContents()
        if !saved.isEmpty { _ = board.writeObjects(saved) }
    }
    let item = NSPasteboardItem()
    _ = item.setString(text, forType: .string)
    // nspasteboard.org markers ask clipboard managers not to record the password.
    for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
        _ = item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
    }
    // currentHostOnly keeps it off Universal Clipboard on nearby devices.
    _ = board.prepareForNewContents(with: .currentHostOnly)
    guard board.writeObjects([item]), board.string(forType: .string) == text else {
        throw NSError(domain: "Could not write password to clipboard", code: 13)
    }
    try key(9, command: true) // Command-V
    Thread.sleep(forTimeInterval: 0.1)
}

func clickElement(_ target: AXUIElement, fast: Bool = false) throws {
    _ = AXUIElementPerformAction(target, "AXScrollToVisible" as CFString)
    Thread.sleep(forTimeInterval: fast ? 0.04 : 0.25)
    var positionRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(target, kAXPositionAttribute as CFString, &positionRef) == .success,
          AXUIElementCopyAttributeValue(target, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let positionValue = positionRef,
          let sizeValue = sizeRef,
          CFGetTypeID(positionValue) == AXValueGetTypeID(),
          CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
        throw NSError(domain: "Could not locate browser control", code: 8)
    }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
          AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
        throw NSError(domain: "Could not read browser control position", code: 9)
    }
    try checkCancellation()
    let center = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: center, mouseButton: .left) else { continue }
        event.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: fast ? 0.015 : (type == .mouseMoved ? 0.2 : 0.06))
    }
}

func isFocused(_ target: AXUIElement) -> Bool {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(target, kAXFocusedAttribute as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == CFBooleanGetTypeID() else { return false }
    return CFBooleanGetValue(raw as! CFBoolean)
}

// Read all snapshot fields with one accessibility request per node.
let snapshotAttributes = [
    kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
    kAXEnabledAttribute, kAXValueAttribute, kAXChildrenAttribute,
] as CFArray

func snapshot() throws -> [[String: String]] {
    guard let window = firstWindow() else { throw NSError(domain: "Chrome window closed", code: 4) }
    restoreIfMinimized(window)
    var nodes: [[String: String]] = []
    func walk(_ element: AXUIElement, _ path: String, _ depth: Int) {
        guard depth < 40, nodes.count < 4000 else { return }
        var raw: CFArray?
        let values = AXUIElementCopyMultipleAttributeValues(element, snapshotAttributes, [], &raw) == .success
            ? (raw as? [CFTypeRef] ?? []) : []
        func field(_ index: Int) -> CFTypeRef? { values.indices.contains(index) ? values[index] : nil }
        let role = stringValue(field(0))
        let title = stringValue(field(1))
        let value = role == "AXTextField" && title != "주소창 및 검색창" || role == "AXSecureTextField"
            ? "" : stringValue(field(4))
        nodes.append(["path": path, "role": role, "title": title,
                      "description": stringValue(field(2)), "value": value,
                      "enabled": stringValue(field(3))])
        for (index, child) in (field(5) as? [AXUIElement] ?? []).enumerated() {
            walk(child, path + "." + String(index), depth + 1)
        }
    }
    walk(window, "root", 0)
    return nodes
}

func navigate(_ destination: String) throws {
    try activate()
    try key(37, command: true) // Command-L
    let board = NSPasteboard.general
    let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
        let copy = NSPasteboardItem()
        for type in item.types {
            if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
    }
    defer {
        board.clearContents()
        if !saved.isEmpty { _ = board.writeObjects(saved) }
    }
    board.clearContents()
    guard board.setString(destination, forType: .string) else {
        throw NSError(domain: "Could not write URL to clipboard", code: 5)
    }
    try key(9, command: true) // Command-V
    try key(36) // Return
    Thread.sleep(forTimeInterval: 0.25)
}

func element(at path: String) -> AXUIElement? {
    guard let window = firstWindow() else { return nil }
    let parts = path.split(separator: ".")
    guard parts.first == "root" else { return nil }
    var current = window
    for part in parts.dropFirst() {
        let siblings = children(current)
        guard let index = Int(part), siblings.indices.contains(index) else { return nil }
        current = siblings[index]
    }
    return current
}

func refreshWithoutFocus() throws {
    guard let window = firstWindow() else { throw NSError(domain: "Chrome window closed", code: 4) }
    restoreIfMinimized(window)
    func refreshButton(in element: AXUIElement, inToolbar: Bool, depth: Int) -> AXUIElement? {
        guard depth < 12 else { return nil }
        let role = attribute(element, kAXRoleAttribute)
        let toolbar = inToolbar || role == "AXToolbar"
        let title = attribute(element, kAXTitleAttribute)
        if toolbar && role == "AXButton" && (title == "새로고침" || title == "다시 로드") {
            return element
        }
        for child in children(element) {
            if let found = refreshButton(in: child, inToolbar: toolbar, depth: depth + 1) {
                return found
            }
        }
        return nil
    }
    guard let button = refreshButton(in: window, inToolbar: false, depth: 0) else {
        throw NSError(domain: "Chrome refresh button not found", code: 10)
    }
    try checkCancellation()
    let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
    guard result == .success else {
        throw NSError(domain: "Chrome background refresh failed", code: Int(result.rawValue))
    }
}

func run(_ action: String, _ path: String, _ expectedRole: String, _ expectedTitle: String,
         _ input: UnsafeBufferPointer<UInt8>, _ emit: NodeSink) throws -> Int32 {
    try checkCancellation()
    switch action {
    case "snapshot":
        for node in try snapshot() {
            guard emit(node["path"]!, node["role"]!, node["title"]!,
                       node["description"]!, node["value"]!, node["enabled"]!) else { return 8 }
        }
    case "navigate":
        try navigate(path)
    case "refresh":
        try refreshWithoutFocus()
    case "click", "click_fast":
        guard let target = element(at: path) else { return 5 }
        let role = attribute(target, kAXRoleAttribute)
        let title = attribute(target, kAXTitleAttribute)
        guard role == expectedRole, title == expectedTitle else { return 6 }
        let fast = action == "click_fast"
        try activate(fast: fast)
        try clickElement(target, fast: fast)
    case "press":
        // For controls that are clipped out of sight, so a mouse click at
        // their position misses them. Chrome performs the control's click.
        guard let target = element(at: path) else { return 5 }
        guard attribute(target, kAXRoleAttribute) == expectedRole,
              attribute(target, kAXTitleAttribute) == expectedTitle else { return 6 }
        try checkCancellation()
        let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
        guard result == .success else {
            throw NSError(domain: "Browser control press failed", code: Int(result.rawValue))
        }
    case "type", "type_paste":
        guard let target = element(at: path) else { return 5 }
        let role = attribute(target, kAXRoleAttribute)
        let title = attribute(target, kAXTitleAttribute)
        guard role == expectedRole, title == expectedTitle,
              role == "AXTextField" || role == "AXSecureTextField" else { return 6 }
        try activate()
        try clickElement(target)
        if !isFocused(target) {
            _ = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard isFocused(target) else {
            throw NSError(domain: "Browser input field did not receive focus", code: 12)
        }
        try key(0, command: true) // Command-A in the focused field
        guard let text = String(bytes: input, encoding: .utf8) else { return 7 }
        if action == "type_paste" {
            try pasteText(text)
            var valueRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(target, kAXValueAttribute as CFString, &valueRef) == .success,
                  let value = valueRef as? String, value.count == text.count else {
                throw NSError(domain: "Password paste did not fill the input", code: 14)
            }
        } else {
            try typeText(text)
        }
    case "close": runningApp.terminate()
    default: return 2
    }
    return 0
}
}
