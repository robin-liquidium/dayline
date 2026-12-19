import AppKit
import Foundation

/// Pure AppKit window controller for creating and editing local Markdown notes.
@MainActor
final class NoteEditorWindowController: NSWindowController, NSWindowDelegate, NoteFormattingTarget {
  private let store: StatusStore
  private let request: NoteEditorRequest
  private let onClose: () -> Void

  let textView: MarkdownTextView
  private let errorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
  private let cancelButton: ClosureButton
  private let saveButton: ClosureButton
  private var storeObserverToken: UUID?

  init(store: StatusStore, request: NoteEditorRequest, onClose: @escaping () -> Void) {
    self.store = store
    self.request = request
    self.onClose = onClose

    let disableSpelling = ProcessInfo.processInfo.arguments.contains("--ui-testing")
    let style = DaylineMarkdownStyle.configuration(compact: false, disableSpellChecking: disableSpelling)
    self.textView = MarkdownTextView(style: style, isEditable: true)
    self.cancelButton = ClosureButton(title: "Cancel", onPress: {})
    self.saveButton = ClosureButton(title: "Save", onPress: {})

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = request.isExisting ? "Note" : "New Note"
    window.minSize = NSSize(width: 440, height: 320)
    window.isReleasedWhenClosed = false
    window.level = store.notesKeepOnTop ? .floating : .normal

    super.init(window: window)
    window.delegate = self

    cancelButton.onPress = { [weak self] in self?.close() }
    saveButton.onPress = { [weak self] in self?.save() }

    buildUI()
    loadInitialNote()
    updateSaveEnabled()

    storeObserverToken = store.addObserver { [weak self] in
      guard let self else { return }
      self.window?.level = self.store.notesKeepOnTop ? .floating : .normal
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    if let token = storeObserverToken {
      let s = store
      Task { @MainActor in s.removeObserver(token) }
    }
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    textView.setAccessibilityIdentifier("noteEditor.text")
    textView.onTextChange = { [weak self] _ in
      self?.updateSaveEnabled()
    }
    textView.onLinkShortcutRequested = { [weak self] in
      self?.presentInsertLinkSheet()
    }

    let scrollView = NSScrollView()
    scrollView.hasVerticalScroller = true
    scrollView.hasHorizontalScroller = false
    scrollView.autohidesScrollers = true
    scrollView.drawsBackground = false
    scrollView.borderType = .noBorder
    scrollView.documentView = textView
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.setAccessibilityIdentifier("noteEditor.text")

    errorLabel.setAccessibilityIdentifier("noteEditor.error")
    errorLabel.isHidden = true

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("noteEditor.cancel")

    saveButton.keyEquivalent = "\r"
    saveButton.setAccessibilityIdentifier("noteEditor.save")

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    spacer.translatesAutoresizingMaskIntoConstraints = false

    let footerRow = NSStackView(views: [errorLabel, spacer, cancelButton, saveButton])
    footerRow.orientation = .horizontal
    footerRow.alignment = .centerY
    footerRow.spacing = 8
    footerRow.translatesAutoresizingMaskIntoConstraints = false

    contentView.addSubview(scrollView)
    contentView.addSubview(footerRow)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
      scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
      scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
      scrollView.bottomAnchor.constraint(equalTo: footerRow.topAnchor, constant: -10),

      footerRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
      footerRow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
      footerRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
    ])
  }

  private func loadInitialNote() {
    guard case .existing(let noteID) = request else { return }
    guard let note = store.localNote(withID: noteID) else {
      errorLabel.stringValue = "Note was not found."
      errorLabel.isHidden = false
      return
    }
    textView.setMarkdown(note.text)
  }

  private var existingNoteID: LocalNoteItem.ID? {
    guard case .existing(let noteID) = request else { return nil }
    return noteID
  }

  private var canSave: Bool {
    !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func updateSaveEnabled() {
    saveButton.isEnabled = canSave
  }

  private func save() {
    guard canSave else { return }
    errorLabel.isHidden = true
    do {
      try store.saveLocalNote(id: existingNoteID, text: textView.string)
      close()
    } catch {
      errorLabel.stringValue = error.localizedDescription.compactLine(limit: 140)
      errorLabel.isHidden = false
    }
  }

  private func presentInsertLinkSheet() {
    guard let window else { return }
    let sheet = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 340, height: 144),
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    let titleLabel = AppKitUI.label("Insert Link", font: .systemFont(ofSize: 13, weight: .bold))
    let messageLabel = AppKitUI.label("Enter the destination URL for the selected text.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
    let urlField = NSTextField()
    urlField.placeholderString = "URL"
    urlField.setAccessibilityLabel("URL")
    urlField.setAccessibilityTitle("URL")
    urlField.translatesAutoresizingMaskIntoConstraints = false

    let insertButton = ClosureButton(title: "Insert") { [weak self, weak window, weak sheet, weak urlField] in
      let url = urlField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if let window, let sheet { window.endSheet(sheet) }
      if !url.isEmpty {
        self?.textView.insertLink(url: url)
      }
    }
    insertButton.keyEquivalent = "\r"
    insertButton.isEnabled = false

    let cancelBtn = ClosureButton(title: "Cancel") { [weak window, weak sheet] in
      if let window, let sheet { window.endSheet(sheet) }
    }
    cancelBtn.keyEquivalent = "\u{1b}"

    let fieldDelegate = LinkURLFieldDelegate { text in
      insertButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    urlField.delegate = fieldDelegate
    objc_setAssociatedObject(sheet, "fieldDelegate", fieldDelegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let buttonRow = NSStackView(views: [spacer, cancelBtn, insertButton])
    buttonRow.orientation = .horizontal
    buttonRow.spacing = 8

    let stack = NSStackView(views: [titleLabel, messageLabel, urlField, buttonRow])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false

    let container = NSView()
    container.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
      stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
      stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
      stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
      urlField.widthAnchor.constraint(equalTo: stack.widthAnchor),
      buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
    sheet.contentView = container
    window.beginSheet(sheet)
    sheet.makeFirstResponder(urlField)
  }

  func windowWillClose(_ notification: Notification) {
    if let token = storeObserverToken {
      store.removeObserver(token)
      storeObserverToken = nil
    }
    onClose()
  }

  // MARK: - NoteFormattingTarget

  @objc func formatBold(_ sender: Any?) { textView.performFormatting(.bold) }
  @objc func formatItalic(_ sender: Any?) { textView.performFormatting(.italic) }
  @objc func formatStrikethrough(_ sender: Any?) { textView.performFormatting(.strikethrough) }
  @objc func formatInlineCode(_ sender: Any?) { textView.performFormatting(.inlineCode) }
  @objc func formatLink(_ sender: Any?) { textView.performFormatting(.link) }
  @objc func formatUnorderedList(_ sender: Any?) { textView.performFormatting(.unorderedList) }
  @objc func formatOrderedList(_ sender: Any?) { textView.performFormatting(.orderedList) }
  @objc func formatBlockquote(_ sender: Any?) { textView.performFormatting(.blockquote) }
  @objc func formatHeading1(_ sender: Any?) { textView.performFormatting(.heading(1)) }
  @objc func formatHeading2(_ sender: Any?) { textView.performFormatting(.heading(2)) }
  @objc func formatHeading3(_ sender: Any?) { textView.performFormatting(.heading(3)) }
}

private final class LinkURLFieldDelegate: NSObject, NSTextFieldDelegate {
  private let onChange: (String) -> Void
  init(onChange: @escaping (String) -> Void) { self.onChange = onChange }
  func controlTextDidChange(_ obj: Notification) {
    if let field = obj.object as? NSTextField {
      onChange(field.stringValue)
    }
  }
}
