// Accessibility driver for bartune-verify, which compiles it on first use:
//   bartune-ax describe <pid> [<window title>]
//   bartune-ax press <pid> <window title> <name>
// System Events cannot read SwiftUI button labels, which macOS exposes only as AXAttributedDescription.
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func text(_ element: AXUIElement, _ name: String) -> String {
    let raw: String = switch attribute(element, name) {
    case let string as String: string
    case let attributed as NSAttributedString: attributed.string
    case let number as NSNumber: number.stringValue
    default: ""
    }
    return raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

struct Node {
    let element: AXUIElement
    let role: String
    let subrole: String
    let roleDescription: String
    let label: String
    let value: String
    let help: String

    init(_ element: AXUIElement) {
        self.element = element
        role = text(element, kAXRoleAttribute)
        subrole = text(element, kAXSubroleAttribute)
        roleDescription = text(element, kAXRoleDescriptionAttribute)
        let title = text(element, kAXTitleAttribute)
        var description = text(element, kAXDescriptionAttribute)
        if description.isEmpty { description = text(element, "AXAttributedDescription") }
        var combined = [title, description == title ? "" : description].filter { !$0.isEmpty }.joined(separator: " / ")
        // SwiftUI grouped-form toggles and pickers keep their label on a sibling linked via AXTitleUIElement.
        if combined.isEmpty,
           let titleRef = attribute(element, kAXTitleUIElementAttribute),
           CFGetTypeID(titleRef) == AXUIElementGetTypeID()
        {
            let titleElement = unsafeBitCast(titleRef, to: AXUIElement.self)
            combined = [
                text(titleElement, kAXTitleAttribute),
                text(titleElement, kAXValueAttribute),
                text(titleElement, kAXDescriptionAttribute),
            ].first { !$0.isEmpty } ?? ""
        }
        label = combined
        value = text(element, kAXValueAttribute)
        help = text(element, kAXHelpAttribute)
    }

    var canPress: Bool {
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success else { return false }
        return (actions as? [String] ?? []).contains(kAXPressAction)
    }
}

func window(pid: pid_t, title: String?) -> AXUIElement {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 5)
    let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let titles = windows.map { text($0, kAXTitleAttribute) }
    let index = title.map { titles.firstIndex(of: $0) } ?? titles.firstIndex { !$0.isEmpty }
    guard let index else {
        fail("no window\(title.map { " titled \"\($0)\"" } ?? ""); open: \(titles.filter { !$0.isEmpty }.joined(separator: ", "))")
    }
    return windows[index]
}

func describe(_ root: AXUIElement) {
    var lines = ["AXWindow \"\(text(root, kAXTitleAttribute))\""]
    func walk(_ element: AXUIElement, depth: Int) {
        for child in children(element) where lines.count < 600 {
            let node = Node(child)
            let shown = !(node.label.isEmpty && node.value.isEmpty && node.help.isEmpty)
            if shown {
                var line = String(repeating: "  ", count: depth) + node.role
                if !node.label.isEmpty { line += " \"\(node.label)\"" }
                if !node.value.isEmpty, node.value != node.label { line += " = \(node.value.prefix(80))" }
                if !node.help.isEmpty, node.label.isEmpty { line += " (help: \(node.help.prefix(80)))" }
                lines.append(line)
            }
            walk(child, depth: shown ? depth + 1 : depth)
        }
    }
    walk(root, depth: 1)
    print(lines.joined(separator: "\n"))
}

/// Presses the first element named `name` that takes AXPress, or selects the row holding it (sidebar tabs).
func press(_ root: AXUIElement, name: String) {
    func matches(_ node: Node) -> Bool {
        if node.label == name || node.value == name { return true }
        if node.label.isEmpty, node.help == name { return true }
        if !node.subrole.isEmpty, node.roleDescription == name { return true }
        return node.label.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.contains(name)
    }
    func performPress(_ element: AXUIElement, inSheet: AXUIElement?) -> Bool {
        let error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if error == .success { return true }
        // Dismissing an AppKit alert sheet can tear down the AX element mid-action and return
        // attributeUnsupported (-25205) or cannotComplete (-25204) even though the button acted.
        if let inSheet, error == .attributeUnsupported || error == .cannotComplete {
            Thread.sleep(forTimeInterval: 0.15)
            let remainingSheets = children(root).filter { Node($0).role == kAXSheetRole }
            if !remainingSheets.contains(where: { CFEqual($0, inSheet) }) {
                return true
            }
        }
        fail("AXPress on \"\(name)\" failed (\(error.rawValue))")
    }
    func walk(_ element: AXUIElement, row: AXUIElement?, inSheet: AXUIElement?) -> String? {
        for child in children(element) {
            let node = Node(child)
            let enclosingRow = node.role == kAXRowRole ? child : row
            if matches(node) {
                if node.canPress {
                    _ = performPress(child, inSheet: inSheet)
                    return "pressed \(node.role) \"\(name)\""
                }
                if let enclosingRow {
                    let error = AXUIElementSetAttributeValue(enclosingRow, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    guard error == .success else { fail("selecting row of \"\(name)\" failed (\(error.rawValue))") }
                    return "selected the row of \"\(name)\""
                }
            }
            if let done = walk(child, row: enclosingRow, inSheet: inSheet) { return done }
        }
        return nil
    }
    let sheets = children(root).filter { Node($0).role == kAXSheetRole }
    for sheet in sheets {
        if let done = walk(sheet, row: nil, inSheet: sheet) {
            print(done)
            return
        }
    }
    guard let done = walk(root, row: nil, inSheet: nil) else { fail("nothing pressable or selectable named \"\(name)\"") }
    print(done)
}

let args = CommandLine.arguments
guard AXIsProcessTrusted() else { fail("the app running this shell needs Accessibility access (System Settings → Privacy & Security)") }
guard args.count >= 3, let pid = pid_t(args[2]) else { fail("usage: bartune-ax describe <pid> [<title>] | press <pid> <title> <name>") }
switch args[1] {
case "describe": describe(window(pid: pid, title: args.count > 3 ? args[3] : nil))
case "press" where args.count == 5: press(window(pid: pid, title: args[3]), name: args[4])
default: fail("usage: bartune-ax describe <pid> [<title>] | press <pid> <title> <name>")
}
