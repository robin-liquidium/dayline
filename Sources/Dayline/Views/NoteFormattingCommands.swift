import AppKit

/// Markdown transformations exposed in the native Format menu.
enum NoteFormattingAction {
  case bold
  case italic
  case strikethrough
  case inlineCode
  case link
  case unorderedList
  case orderedList
  case blockquote
  case heading(Int)

  var diagnosticName: String {
    switch self {
    case .bold: "bold"
    case .italic: "italic"
    case .strikethrough: "strikethrough"
    case .inlineCode: "inline code"
    case .link: "link"
    case .unorderedList: "unordered list"
    case .orderedList: "ordered list"
    case .blockquote: "blockquote"
    case .heading(let level): "heading \(level)"
    }
  }
}

/// Responder-chain protocol adopted by the active note editor window / text view.
@MainActor
@objc protocol NoteFormattingTarget: AnyObject {
  @objc func formatBold(_ sender: Any?)
  @objc func formatItalic(_ sender: Any?)
  @objc func formatStrikethrough(_ sender: Any?)
  @objc func formatInlineCode(_ sender: Any?)
  @objc func formatLink(_ sender: Any?)
  @objc func formatUnorderedList(_ sender: Any?)
  @objc func formatOrderedList(_ sender: Any?)
  @objc func formatBlockquote(_ sender: Any?)
  @objc func formatHeading1(_ sender: Any?)
  @objc func formatHeading2(_ sender: Any?)
  @objc func formatHeading3(_ sender: Any?)
}

/// Builds the native macOS Format menu whose shortcuts route through the responder chain
/// to whichever note editor window is currently key.
enum NoteFormattingMenuBuilder {
  static func makeFormatMenuItem() -> NSMenuItem {
    let menuItem = NSMenuItem()
    let menu = NSMenu(title: "Format")

    func add(_ title: String, action: Selector, key: String, modifiers: NSEvent.ModifierFlags) {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = modifiers
      menu.addItem(item)
    }

    add("Bold", action: #selector(NoteFormattingTarget.formatBold(_:)), key: "b", modifiers: [.command])
    add("Italic", action: #selector(NoteFormattingTarget.formatItalic(_:)), key: "i", modifiers: [.command])
    add("Strikethrough", action: #selector(NoteFormattingTarget.formatStrikethrough(_:)), key: "x", modifiers: [.command, .shift])
    add("Inline Code", action: #selector(NoteFormattingTarget.formatInlineCode(_:)), key: "`", modifiers: [.command, .shift])
    add("Link", action: #selector(NoteFormattingTarget.formatLink(_:)), key: "k", modifiers: [.command])

    menu.addItem(.separator())

    add("Bulleted List", action: #selector(NoteFormattingTarget.formatUnorderedList(_:)), key: "8", modifiers: [.command, .shift])
    add("Numbered List", action: #selector(NoteFormattingTarget.formatOrderedList(_:)), key: "7", modifiers: [.command, .shift])
    add("Block Quote", action: #selector(NoteFormattingTarget.formatBlockquote(_:)), key: "9", modifiers: [.command, .shift])

    menu.addItem(.separator())

    add("Heading 1", action: #selector(NoteFormattingTarget.formatHeading1(_:)), key: "1", modifiers: [.command, .option])
    add("Heading 2", action: #selector(NoteFormattingTarget.formatHeading2(_:)), key: "2", modifiers: [.command, .option])
    add("Heading 3", action: #selector(NoteFormattingTarget.formatHeading3(_:)), key: "3", modifiers: [.command, .option])

    menuItem.submenu = menu
    return menuItem
  }
}
