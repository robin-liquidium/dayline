import AppKit

/// Native visual defaults shared by the note editor and its rendering tests.
enum NoteEditorAppearance {
  static let bodyFont = NSFont.systemFont(ofSize: 14)
}

/// Custom attributes marking raw list and task tokens so the text view renders
/// clean visual bullets and clickable checkboxes while preserving raw Markdown.
extension NSAttributedString.Key {
  static let bulletListMarker = NSAttributedString.Key("BulletListMarker")
  static let taskListCheckbox = NSAttributedString.Key("TaskListCheckbox")
}

/// Lightweight pure-AppKit `NSTextView` with live Markdown styling, syntax marker hiding,
/// list continuation on Return, and Format menu actions — zero SwiftUI or external packages.
final class MarkdownTextView: NSTextView {
  let style: DaylineMarkdownStyle
  var onTextChange: ((String) -> Void)?
  var onLinkShortcutRequested: (() -> Void)?

  private var isRestyling = false

  private static let boldItalicRegex = try! NSRegularExpression(pattern: #"(?<!\*)\*\*\*(?=\S)(.+?)(?<=\S)\*\*\*(?!\*)"#)
  private static let boldRegex = try! NSRegularExpression(pattern: #"(?<!\*)\*\*(?=\S)(.+?)(?<=\S)\*\*(?!\*)|(?<!_)__(?=\S)(.+?)(?<=\S)__(?!_)"#)
  private static let italicRegex = try! NSRegularExpression(pattern: #"(?<!\*)\*(?!\*)(?=\S)([^\*\n]+?)(?<=\S)\*(?!\*)|(?<!\w)_(?!_)(?=\S)([^_\n]+?)(?<=\S)_(?!\w)"#)
  private static let strikeRegex = try! NSRegularExpression(pattern: #"~~(?=\S)(.+?)(?<=\S)~~"#)
  private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
  private static let linkRegex = try! NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\(([^()\s]+)\)"#)
  private static let headingRegex = try! NSRegularExpression(pattern: #"^(#{1,6})(\s+)(.*)$"#)
  private static let taskRegex = try! NSRegularExpression(pattern: #"^(\s*)([*\-+])(\s+)\[([ xX])\](\s+)(.*)$"#)
  private static let bulletRegex = try! NSRegularExpression(pattern: #"^(\s*)([*\-+])(\s+)(.*)$"#)
  private static let orderedRegex = try! NSRegularExpression(pattern: #"^(\s*)(\d+\.)(\s+)(.*)$"#)
  private static let quoteRegex = try! NSRegularExpression(pattern: #"^(\s*>+)(\s?)(.*)$"#)

  init(style: DaylineMarkdownStyle, isEditable: Bool) {
    self.style = style
    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    textStorage.addLayoutManager(layoutManager)
    let textContainer = NSTextContainer(containerSize: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
    textContainer.widthTracksTextView = true
    layoutManager.addTextContainer(textContainer)

    super.init(frame: .zero, textContainer: textContainer)

    self.isEditable = isEditable
    self.isSelectable = true
    self.isRichText = false
    self.importsGraphics = false
    self.allowsUndo = isEditable
    self.drawsBackground = false
    self.font = style.bodyFont
    self.textColor = .labelColor
    self.insertionPointColor = .controlAccentColor
    self.textContainerInset = style.textInsets
    self.isAutomaticQuoteSubstitutionEnabled = false
    self.isAutomaticDashSubstitutionEnabled = false
    self.isAutomaticTextReplacementEnabled = false
    self.isAutomaticLinkDetectionEnabled = false
    self.isContinuousSpellCheckingEnabled = style.continuousSpellChecking
    self.isGrammarCheckingEnabled = false
    self.isAutomaticSpellingCorrectionEnabled = false
    self.isVerticallyResizable = true
    self.isHorizontallyResizable = false
    self.autoresizingMask = [.width]
    self.minSize = NSSize(width: 0, height: 0)
    self.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    self.linkTextAttributes = [
      .foregroundColor: NSColor.linkColor,
      .underlineStyle: NSUnderlineStyle.single.rawValue,
      .cursor: NSCursor.pointingHand,
    ]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Sets the raw Markdown source and styles it immediately without triggering `onTextChange`.
  func setMarkdown(_ markdown: String) {
    guard string != markdown else {
      restyleDocument()
      return
    }
    isRestyling = true
    string = markdown
    isRestyling = false
    restyleDocument()
  }

  override func didChangeText() {
    super.didChangeText()
    guard !isRestyling else { return }
    restyleDocument()
    onTextChange?(string)
  }

  override func setSelectedRanges(
    _ ranges: [NSValue],
    affinity: NSSelectionAffinity,
    stillSelecting stillSelectingFlag: Bool
  ) {
    super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
    if !isRestyling, isEditable, !stillSelectingFlag {
      restyleDocument()
    }
  }

  override func insertNewline(_ sender: Any?) {
    guard isEditable else {
      super.insertNewline(sender)
      return
    }
    let nsString = string as NSString
    let sel = selectedRange()
    guard sel.length == 0 else {
      super.insertNewline(sender)
      return
    }
    let lineRange = nsString.lineRange(for: NSRange(location: sel.location, length: 0))
    let lineText = nsString.substring(with: lineRange).trimmingCharacters(in: CharacterSet.newlines)
    let lineNS = lineText as NSString
    let fullLine = NSRange(location: 0, length: lineNS.length)

    if let match = Self.taskRegex.firstMatch(in: lineText, range: fullLine) {
      let indent = lineNS.substring(with: match.range(at: 1))
      let marker = lineNS.substring(with: match.range(at: 2))
      let spaceAfterMarker = lineNS.substring(with: match.range(at: 3))
      let spaceAfterBox = lineNS.substring(with: match.range(at: 5))
      let content = lineNS.substring(with: match.range(at: 6))
      if content.trimmingCharacters(in: .whitespaces).isEmpty {
        let removeRange = NSRange(location: lineRange.location, length: lineNS.length)
        if shouldChangeText(in: removeRange, replacementString: "") {
          textStorage?.replaceCharacters(in: removeRange, with: "")
          didChangeText()
        }
        return
      }
      let continuation = "\n\(indent)\(marker)\(spaceAfterMarker)[ ]\(spaceAfterBox)"
      if shouldChangeText(in: sel, replacementString: continuation) {
        textStorage?.replaceCharacters(in: sel, with: continuation)
        setSelectedRange(NSRange(location: sel.location + (continuation as NSString).length, length: 0))
        didChangeText()
      }
      return
    }

    if let match = Self.bulletRegex.firstMatch(in: lineText, range: fullLine) {
      let indent = lineNS.substring(with: match.range(at: 1))
      let marker = lineNS.substring(with: match.range(at: 2))
      let space = lineNS.substring(with: match.range(at: 3))
      let content = lineNS.substring(with: match.range(at: 4))
      if content.trimmingCharacters(in: .whitespaces).isEmpty {
        // Exit bullet list on an empty item.
        let removeRange = NSRange(location: lineRange.location, length: lineNS.length)
        if shouldChangeText(in: removeRange, replacementString: "") {
          textStorage?.replaceCharacters(in: removeRange, with: "")
          didChangeText()
        }
        return
      }
      let continuation = "\n\(indent)\(marker)\(space)"
      if shouldChangeText(in: sel, replacementString: continuation) {
        textStorage?.replaceCharacters(in: sel, with: continuation)
        setSelectedRange(NSRange(location: sel.location + (continuation as NSString).length, length: 0))
        didChangeText()
      }
      return
    }

    if let match = Self.orderedRegex.firstMatch(in: lineText, range: fullLine) {
      let indent = lineNS.substring(with: match.range(at: 1))
      let numberToken = lineNS.substring(with: match.range(at: 2))
      let space = lineNS.substring(with: match.range(at: 3))
      let content = lineNS.substring(with: match.range(at: 4))
      if content.trimmingCharacters(in: .whitespaces).isEmpty {
        let removeRange = NSRange(location: lineRange.location, length: lineNS.length)
        if shouldChangeText(in: removeRange, replacementString: "") {
          textStorage?.replaceCharacters(in: removeRange, with: "")
          didChangeText()
        }
        return
      }
      let nextNumber = (Int(numberToken.dropLast()) ?? 0) + 1
      let continuation = "\n\(indent)\(nextNumber).\(space)"
      if shouldChangeText(in: sel, replacementString: continuation) {
        textStorage?.replaceCharacters(in: sel, with: continuation)
        setSelectedRange(NSRange(location: sel.location + (continuation as NSString).length, length: 0))
        didChangeText()
      }
      return
    }

    super.insertNewline(sender)
  }

  /// Draws crisp visual bullet glyphs and interactive task checkboxes while keeping raw Markdown intact.
  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard let layoutManager, let textStorage else { return }
    let fullRange = NSRange(location: 0, length: textStorage.length)
    guard fullRange.length > 0 else { return }

    let origin = textContainerOrigin
    let padding = textContainer?.lineFragmentPadding ?? 0
    NSColor.secondaryLabelColor.setFill()
    textStorage.enumerateAttribute(.bulletListMarker, in: fullRange, options: []) { value, range, _ in
      guard value as? Bool == true else { return }
      let glyphIndex = layoutManager.glyphIndexForCharacter(at: range.location)
      guard glyphIndex < layoutManager.numberOfGlyphs else { return }
      let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
      let pStyle = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
      let indent = pStyle?.firstLineHeadIndent ?? style.listIndentPerLevel
      let bulletSize: CGFloat = style.compact ? 4.5 : 5.0
      let bulletRect = NSRect(
        x: origin.x + padding + indent + 2,
        y: origin.y + lineRect.midY - bulletSize / 2,
        width: bulletSize,
        height: bulletSize
      )
      if bulletRect.intersects(rect) {
        NSBezierPath(ovalIn: bulletRect).fill()
      }
    }

    textStorage.enumerateAttribute(.taskListCheckbox, in: fullRange, options: []) { value, range, _ in
      guard let isChecked = value as? Bool,
            let boxRect = checkboxRect(forCharacterAt: range.location),
            boxRect.intersects(rect) else { return }
      let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 3.2, yRadius: 3.2)
      if isChecked {
        NSColor.controlAccentColor.setFill()
        boxPath.fill()
        let check = NSBezierPath()
        check.lineWidth = 1.5
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        check.move(to: NSPoint(x: boxRect.minX + boxRect.width * 0.24, y: boxRect.midY + 0.2))
        check.line(to: NSPoint(x: boxRect.minX + boxRect.width * 0.44, y: boxRect.maxY - boxRect.height * 0.26))
        check.line(to: NSPoint(x: boxRect.maxX - boxRect.width * 0.22, y: boxRect.minY + boxRect.height * 0.28))
        NSColor.white.setStroke()
        check.stroke()
      } else {
        NSColor.tertiaryLabelColor.setStroke()
        boxPath.lineWidth = 1.25
        boxPath.stroke()
      }
    }
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if isEditable, toggleTaskCheckbox(at: point) {
      return
    }
    super.mouseDown(with: event)
  }

  /// Toggles the Markdown task checkbox (`- [ ]` ↔ `- [x]`) hit by `point` through the
  /// normal undoable `NSTextView` edit path. Returns `true` when a checkbox was toggled.
  @discardableResult
  func toggleTaskCheckbox(at point: NSPoint) -> Bool {
    guard isEditable, let textStorage else { return false }
    let fullRange = NSRange(location: 0, length: textStorage.length)
    guard fullRange.length > 0 else { return false }

    var hitRange: NSRange?
    var hitChecked = false
    textStorage.enumerateAttribute(.taskListCheckbox, in: fullRange, options: []) { value, range, stop in
      guard let isChecked = value as? Bool,
            let boxRect = checkboxRect(forCharacterAt: range.location) else { return }
      if boxRect.insetBy(dx: -3, dy: -3).contains(point) {
        hitRange = range
        hitChecked = isChecked
        stop.pointee = true
      }
    }

    guard let bracketRange = hitRange, bracketRange.length == 3 else { return false }
    let stateRange = NSRange(location: bracketRange.location + 1, length: 1)
    guard NSMaxRange(stateRange) <= textStorage.length else { return false }
    let replacement = hitChecked ? " " : "x"
    if shouldChangeText(in: stateRange, replacementString: replacement) {
      textStorage.replaceCharacters(in: stateRange, with: replacement)
      didChangeText()
      return true
    }
    return false
  }

  /// Computes the drawn checkbox rect for a `.taskListCheckbox` attribute starting at `charIndex`.
  func checkboxRect(forCharacterAt charIndex: Int) -> NSRect? {
    guard let layoutManager, let textStorage, charIndex < textStorage.length else { return nil }
    let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
    guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
    let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
    let pStyle = textStorage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle
    let boxSize: CGFloat = style.compact ? 12 : 13
    let indent = pStyle?.firstLineHeadIndent ?? style.listIndentPerLevel
    let origin = textContainerOrigin
    let padding = textContainer?.lineFragmentPadding ?? 0
    return NSRect(
      x: origin.x + padding + indent,
      y: origin.y + lineRect.midY - boxSize / 2,
      width: boxSize,
      height: boxSize
    )
  }

  // MARK: - Formatting Actions

  func performFormatting(_ action: NoteFormattingAction) {
    guard isEditable else { return }
    if case .link = action {
      onLinkShortcutRequested?()
      return
    }
    DaylineDiagnostics.record("Note formatting command requested: \(action.diagnosticName)", category: .interaction)
    switch action {
    case .bold:
      toggleInlineWrapper("**")
    case .italic:
      toggleInlineWrapper("*")
    case .strikethrough:
      toggleInlineWrapper("~~")
    case .inlineCode:
      toggleInlineWrapper("`")
    case .link:
      break
    case .unorderedList:
      toggleLinePrefix("- ")
    case .orderedList:
      toggleOrderedList()
    case .blockquote:
      toggleLinePrefix("> ")
    case .heading(let level):
      toggleHeading(level: level)
    }
  }

  func insertLink(url: String) {
    guard isEditable, !url.isEmpty else { return }
    DaylineDiagnostics.record("Note formatting command requested: link", category: .interaction)
    let sel = selectedRange()
    let nsString = string as NSString
    let label = sel.length > 0 ? nsString.substring(with: sel) : url
    let replacement = "[\(label)](\(url))"
    if shouldChangeText(in: sel, replacementString: replacement) {
      textStorage?.replaceCharacters(in: sel, with: replacement)
      let newCursor = sel.location + (replacement as NSString).length
      setSelectedRange(NSRange(location: newCursor, length: 0))
      didChangeText()
    }
  }

  private func toggleInlineWrapper(_ marker: String) {
    let sel = selectedRange()
    let nsString = string as NSString
    let markerLen = (marker as NSString).length
    let selected = nsString.substring(with: sel)

    // Unwrap if already surrounded by this marker.
    if sel.location >= markerLen,
       sel.location + sel.length + markerLen <= nsString.length {
      let beforeRange = NSRange(location: sel.location - markerLen, length: markerLen)
      let afterRange = NSRange(location: sel.location + sel.length, length: markerLen)
      if nsString.substring(with: beforeRange) == marker && nsString.substring(with: afterRange) == marker {
        let combined = NSRange(location: beforeRange.location, length: sel.length + markerLen * 2)
        if shouldChangeText(in: combined, replacementString: selected) {
          textStorage?.replaceCharacters(in: combined, with: selected)
          setSelectedRange(NSRange(location: beforeRange.location, length: sel.length))
          didChangeText()
        }
        return
      }
    }

    let replacement = "\(marker)\(selected)\(marker)"
    if shouldChangeText(in: sel, replacementString: replacement) {
      textStorage?.replaceCharacters(in: sel, with: replacement)
      let innerLocation = sel.location + markerLen
      setSelectedRange(NSRange(location: innerLocation, length: sel.length))
      didChangeText()
    }
  }

  private func toggleLinePrefix(_ prefix: String) {
    let nsString = string as NSString
    let sel = selectedRange()
    let lineRange = nsString.lineRange(for: sel)
    let block = nsString.substring(with: lineRange)
    let lines = block.components(separatedBy: "\n")
    let hasTrailingNewline = block.hasSuffix("\n")
    let editableLines = hasTrailingNewline ? Array(lines.dropLast()) : lines

    let hasPrefixedLine = editableLines.contains { $0.hasPrefix(prefix) }
    let allPrefixed = hasPrefixedLine && editableLines.allSatisfy { $0.isEmpty || $0.hasPrefix(prefix) }
    let transformed = editableLines.map { line -> String in
      if allPrefixed {
        return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : line
      }
      return "\(prefix)\(line)"
    }
    let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
    if shouldChangeText(in: lineRange, replacementString: replacement) {
      textStorage?.replaceCharacters(in: lineRange, with: replacement)
      let newEnd = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
      setSelectedRange(NSRange(location: newEnd, length: 0))
      didChangeText()
    }
  }

  private func toggleOrderedList() {
    let nsString = string as NSString
    let sel = selectedRange()
    let lineRange = nsString.lineRange(for: sel)
    let block = nsString.substring(with: lineRange)
    let lines = block.components(separatedBy: "\n")
    let hasTrailingNewline = block.hasSuffix("\n")
    let editableLines = hasTrailingNewline ? Array(lines.dropLast()) : lines

    var index = 1
    let transformed = editableLines.map { line -> String in
      let result = "\(index). \(line)"
      index += 1
      return result
    }
    let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
    if shouldChangeText(in: lineRange, replacementString: replacement) {
      textStorage?.replaceCharacters(in: lineRange, with: replacement)
      let newEnd = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
      setSelectedRange(NSRange(location: newEnd, length: 0))
      didChangeText()
    }
  }

  private func toggleHeading(level: Int) {
    let clamped = min(max(level, 1), 6)
    let prefix = String(repeating: "#", count: clamped) + " "
    let nsString = string as NSString
    let sel = selectedRange()
    let lineRange = nsString.lineRange(for: sel)
    let block = nsString.substring(with: lineRange)
    let lines = block.components(separatedBy: "\n")
    let hasTrailingNewline = block.hasSuffix("\n")
    let editableLines = hasTrailingNewline ? Array(lines.dropLast()) : lines

    let transformed = editableLines.map { line -> String in
      let stripped = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
      if line.hasPrefix(prefix) {
        return stripped
      }
      return "\(prefix)\(stripped)"
    }
    let replacement = transformed.joined(separator: "\n") + (hasTrailingNewline ? "\n" : "")
    if shouldChangeText(in: lineRange, replacementString: replacement) {
      textStorage?.replaceCharacters(in: lineRange, with: replacement)
      let newEnd = lineRange.location + (replacement as NSString).length - (hasTrailingNewline ? 1 : 0)
      setSelectedRange(NSRange(location: newEnd, length: 0))
      didChangeText()
    }
  }

  // MARK: - Markdown Styling Pass

  func restyleDocument() {
    guard let storage = textStorage else { return }
    let fullText = storage.string
    let nsText = fullText as NSString
    let fullLength = nsText.length
    let savedSelection = selectedRange()

    isRestyling = true
    defer { isRestyling = false }

    let baseParagraph = NSMutableParagraphStyle()
    baseParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
    baseParagraph.lineSpacing = style.lineHeightExtraSpacing

    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: style.bodyFont,
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: baseParagraph,
    ]

    storage.beginEditing()
    if fullLength > 0 {
      let fullRange = NSRange(location: 0, length: fullLength)
      storage.setAttributes(baseAttrs, range: fullRange)

      let activeSelection = isEditable ? savedSelection : NSRange(location: NSNotFound, length: 0)
      var inCodeFence = false
      var cursor = 0

      let codeFont = NSFont.monospacedSystemFont(
        ofSize: style.bodyFont.pointSize * style.codeFontScale,
        weight: .regular
      )

      while cursor < fullLength {
        let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
        cursor = NSMaxRange(lineRange)

        var contentLength = lineRange.length
        if contentLength > 0, nsText.character(at: lineRange.location + contentLength - 1) == 0x0A {
          contentLength -= 1
        }
        let contentRange = NSRange(location: lineRange.location, length: contentLength)
        let lineString = nsText.substring(with: contentRange)
        let trimmed = lineString.trimmingCharacters(in: .whitespaces)
        let cursorOnLine = isEditable
          && activeSelection.location != NSNotFound
          && activeSelection.location >= lineRange.location
          && activeSelection.location <= NSMaxRange(contentRange)

        if trimmed.hasPrefix("```") {
          inCodeFence.toggle()
          let fenceParagraph = NSMutableParagraphStyle()
          fenceParagraph.firstLineHeadIndent = style.codeBlockIndent
          fenceParagraph.headIndent = style.codeBlockIndent
          storage.addAttributes([
            .font: codeFont,
            .foregroundColor: NSColor.tertiaryLabelColor,
            .backgroundColor: NSColor.quaternaryLabelColor,
            .paragraphStyle: fenceParagraph,
          ], range: contentRange)
          continue
        }

        if inCodeFence {
          let codeParagraph = NSMutableParagraphStyle()
          codeParagraph.firstLineHeadIndent = style.codeBlockIndent
          codeParagraph.headIndent = style.codeBlockIndent
          codeParagraph.lineSpacing = 1
          storage.addAttributes([
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
            .backgroundColor: NSColor.quaternaryLabelColor,
            .paragraphStyle: codeParagraph,
          ], range: contentRange)
          continue
        }

        let localRange = NSRange(location: 0, length: contentLength)
        var lineBaseFont = style.bodyFont

        if let match = Self.headingRegex.firstMatch(in: lineString, range: localRange) {
          let level = min(max(match.range(at: 1).length, 1), 6)
          let multiplier = style.headingMultipliers[level - 1]
          let topEm = style.headingTopSpacingEm[level - 1]
          let headingFont = NSFont.systemFont(ofSize: style.bodyFont.pointSize * multiplier, weight: .bold)
          lineBaseFont = headingFont

          let headingParagraph = NSMutableParagraphStyle()
          headingParagraph.paragraphSpacingBefore = lineRange.location == 0 ? 0 : style.bodyFont.pointSize * topEm
          headingParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
          headingParagraph.lineSpacing = style.lineHeightExtraSpacing

          storage.addAttributes([
            .font: headingFont,
            .paragraphStyle: headingParagraph,
          ], range: contentRange)

          let markerRange = NSRange(
            location: contentRange.location + match.range(at: 1).location,
            length: match.range(at: 1).length + match.range(at: 2).length
          )
          applySyntaxMarkerStyle(storage: storage, range: markerRange, reveal: cursorOnLine, baseFont: headingFont)
        } else if let match = Self.taskRegex.firstMatch(in: lineString, range: localRange) {
          let indentSpaces = match.range(at: 1).length
          let level = max(1, indentSpaces / 2 + 1)
          let gutterWidth: CGFloat = style.compact ? 18 : 20
          let firstIndent = style.listIndentPerLevel * CGFloat(level - 1) + 2

          let listParagraph = NSMutableParagraphStyle()
          listParagraph.firstLineHeadIndent = firstIndent
          listParagraph.headIndent = firstIndent + gutterWidth
          listParagraph.lineSpacing = style.lineHeightExtraSpacing + style.listExtraLineHeight
          listParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
          storage.addAttribute(.paragraphStyle, value: listParagraph, range: contentRange)

          let stateChar = (lineString as NSString).substring(with: match.range(at: 4))
          let isChecked = stateChar == "x" || stateChar == "X"
          let bracketRange = NSRange(
            location: contentRange.location + match.range(at: 4).location - 1,
            length: 3
          )
          let prefixEnd = NSMaxRange(match.range(at: 5))
          let fullPrefixRange = NSRange(location: contentRange.location, length: prefixEnd)
          storage.addAttribute(.taskListCheckbox, value: isChecked, range: bracketRange)
          applySyntaxMarkerStyle(storage: storage, range: fullPrefixRange, reveal: false, baseFont: style.bodyFont)
          if fullPrefixRange.length > 0 {
            storage.addAttribute(
              .kern,
              value: gutterWidth,
              range: NSRange(location: NSMaxRange(fullPrefixRange) - 1, length: 1)
            )
          }

          if isChecked {
            let bodyRange = NSRange(
              location: contentRange.location + match.range(at: 6).location,
              length: match.range(at: 6).length
            )
            if bodyRange.length > 0 {
              storage.addAttributes([
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .foregroundColor: NSColor.secondaryLabelColor,
              ], range: bodyRange)
            }
          }
        } else if let match = Self.bulletRegex.firstMatch(in: lineString, range: localRange) {
          let indentSpaces = match.range(at: 1).length
          let level = max(1, indentSpaces / 2 + 1)
          let gutterWidth: CGFloat = 14
          let firstIndent = style.listIndentPerLevel * CGFloat(level - 1) + 4

          let listParagraph = NSMutableParagraphStyle()
          listParagraph.firstLineHeadIndent = firstIndent
          listParagraph.headIndent = firstIndent + gutterWidth
          listParagraph.lineSpacing = style.lineHeightExtraSpacing + style.listExtraLineHeight
          listParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
          storage.addAttribute(.paragraphStyle, value: listParagraph, range: contentRange)

          let markerRange = NSRange(
            location: contentRange.location + match.range(at: 2).location,
            length: match.range(at: 2).length
          )
          let markerAndSpace = NSRange(
            location: contentRange.location + match.range(at: 1).location,
            length: match.range(at: 1).length + match.range(at: 2).length + match.range(at: 3).length
          )
          storage.addAttribute(.bulletListMarker, value: true, range: markerRange)
          applySyntaxMarkerStyle(storage: storage, range: markerAndSpace, reveal: false, baseFont: style.bodyFont)
          if markerAndSpace.length > 0 {
            storage.addAttribute(
              .kern,
              value: gutterWidth,
              range: NSRange(location: NSMaxRange(markerAndSpace) - 1, length: 1)
            )
          }
        } else if let match = Self.orderedRegex.firstMatch(in: lineString, range: localRange) {
          let indentSpaces = match.range(at: 1).length
          let level = max(1, indentSpaces / 2 + 1)
          let firstIndent = style.listIndentPerLevel * CGFloat(level)
          let listParagraph = NSMutableParagraphStyle()
          listParagraph.firstLineHeadIndent = firstIndent
          listParagraph.headIndent = firstIndent + 18
          listParagraph.lineSpacing = style.lineHeightExtraSpacing + style.listExtraLineHeight
          listParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
          storage.addAttribute(.paragraphStyle, value: listParagraph, range: contentRange)

          let numRange = NSRange(
            location: contentRange.location + match.range(at: 2).location,
            length: match.range(at: 2).length
          )
          storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: numRange)
        } else if let match = Self.quoteRegex.firstMatch(in: lineString, range: localRange) {
          let quoteParagraph = NSMutableParagraphStyle()
          quoteParagraph.firstLineHeadIndent = style.listIndentPerLevel
          quoteParagraph.headIndent = style.listIndentPerLevel
          quoteParagraph.lineSpacing = style.lineHeightExtraSpacing + style.blockquoteExtraLineHeight
          quoteParagraph.paragraphSpacing = style.bodyFont.pointSize * style.paragraphSpacingFactor
          storage.addAttributes([
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: quoteParagraph,
          ], range: contentRange)
          let markerRange = NSRange(
            location: contentRange.location + match.range(at: 1).location,
            length: match.range(at: 1).length + match.range(at: 2).length
          )
          storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: markerRange)
        }

        styleInlineMarkdown(
          in: storage,
          lineString: lineString,
          lineOffset: contentRange.location,
          baseFont: lineBaseFont,
          codeFont: codeFont,
          activeSelection: activeSelection
        )
      }
    }
    storage.endEditing()
    typingAttributes = baseAttrs
    needsDisplay = true
  }

  private func styleInlineMarkdown(
    in storage: NSTextStorage,
    lineString: String,
    lineOffset: Int,
    baseFont: NSFont,
    codeFont: NSFont,
    activeSelection: NSRange
  ) {
    let localRange = NSRange(location: 0, length: (lineString as NSString).length)
    guard localRange.length > 0 else { return }

    // Track inline code spans so emphasis inside backticks is left untouched.
    var protectedRanges: [NSRange] = []
    for match in Self.inlineCodeRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      let inner = shift(match.range(at: 1), by: lineOffset)
      protectedRanges.append(full)
      let reveal = intersects(selection: activeSelection, range: full)
      storage.addAttributes([
        .font: codeFont,
        .backgroundColor: NSColor.quaternaryLabelColor,
      ], range: inner)
      applySyntaxMarkerStyle(
        storage: storage,
        range: NSRange(location: full.location, length: 1),
        reveal: reveal,
        baseFont: codeFont
      )
      applySyntaxMarkerStyle(
        storage: storage,
        range: NSRange(location: NSMaxRange(full) - 1, length: 1),
        reveal: reveal,
        baseFont: codeFont
      )
    }

    // Links: [text](url)
    for match in Self.linkRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      guard !overlaps(full, protectedRanges) else { continue }
      let labelRange = shift(match.range(at: 1), by: lineOffset)
      let urlString = (lineString as NSString).substring(with: match.range(at: 2))
      let reveal = intersects(selection: activeSelection, range: full)
      if let url = URL(string: urlString),
         let scheme = url.scheme?.lowercased(),
         ["http", "https", "mailto"].contains(scheme) {
        storage.addAttributes([
          .link: url,
          .foregroundColor: NSColor.linkColor,
          .underlineStyle: NSUnderlineStyle.single.rawValue,
        ], range: labelRange)
      }
      applySyntaxMarkerStyle(
        storage: storage,
        range: NSRange(location: full.location, length: 1),
        reveal: reveal,
        baseFont: baseFont
      )
      let suffixLoc = NSMaxRange(labelRange)
      applySyntaxMarkerStyle(
        storage: storage,
        range: NSRange(location: suffixLoc, length: NSMaxRange(full) - suffixLoc),
        reveal: reveal,
        baseFont: baseFont
      )
    }

    // Bold + italic: ***text***
    var emphasisClaimed = protectedRanges
    for match in Self.boldItalicRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      guard !overlaps(full, emphasisClaimed) else { continue }
      emphasisClaimed.append(full)
      let inner = shift(match.range(at: 1), by: lineOffset)
      let reveal = intersects(selection: activeSelection, range: full)
      let font = fontWithTraits([.bold, .italic], from: baseFont)
      storage.addAttribute(.font, value: font, range: inner)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: full.location, length: 3), reveal: reveal, baseFont: baseFont)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: NSMaxRange(full) - 3, length: 3), reveal: reveal, baseFont: baseFont)
    }

    // Bold: **text** or __text__
    for match in Self.boldRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      guard !overlaps(full, emphasisClaimed) else { continue }
      emphasisClaimed.append(full)
      let innerLocal = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
      let inner = shift(innerLocal, by: lineOffset)
      let reveal = intersects(selection: activeSelection, range: full)
      let font = fontWithTraits([.bold], from: baseFont)
      storage.addAttribute(.font, value: font, range: inner)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: full.location, length: 2), reveal: reveal, baseFont: baseFont)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: NSMaxRange(full) - 2, length: 2), reveal: reveal, baseFont: baseFont)
    }

    // Italic: *text* or _text_
    for match in Self.italicRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      guard !overlaps(full, emphasisClaimed) else { continue }
      emphasisClaimed.append(full)
      let innerLocal = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
      let inner = shift(innerLocal, by: lineOffset)
      let reveal = intersects(selection: activeSelection, range: full)
      let font = fontWithTraits([.italic], from: baseFont)
      storage.addAttribute(.font, value: font, range: inner)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: full.location, length: 1), reveal: reveal, baseFont: baseFont)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: NSMaxRange(full) - 1, length: 1), reveal: reveal, baseFont: baseFont)
    }

    // Strikethrough: ~~text~~
    for match in Self.strikeRegex.matches(in: lineString, range: localRange) {
      let full = shift(match.range, by: lineOffset)
      guard !overlaps(full, protectedRanges) else { continue }
      let inner = shift(match.range(at: 1), by: lineOffset)
      let reveal = intersects(selection: activeSelection, range: full)
      storage.addAttributes([
        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
        .foregroundColor: NSColor.secondaryLabelColor,
      ], range: inner)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: full.location, length: 2), reveal: reveal, baseFont: baseFont)
      applySyntaxMarkerStyle(storage: storage, range: NSRange(location: NSMaxRange(full) - 2, length: 2), reveal: reveal, baseFont: baseFont)
    }
  }

  private func applySyntaxMarkerStyle(
    storage: NSTextStorage,
    range: NSRange,
    reveal: Bool,
    baseFont: NSFont
  ) {
    guard range.length > 0, NSMaxRange(range) <= storage.length else { return }
    if reveal {
      storage.addAttributes([
        .font: baseFont,
        .foregroundColor: NSColor.tertiaryLabelColor,
      ], range: range)
    } else {
      storage.addAttributes([
        .font: NSFont.systemFont(ofSize: DaylineMarkdownStyle.hiddenMarkerFontSize),
        .foregroundColor: NSColor.clear,
      ], range: range)
    }
  }

  private func fontWithTraits(_ traits: NSFontDescriptor.SymbolicTraits, from base: NSFont) -> NSFont {
    let combined = base.fontDescriptor.symbolicTraits.union(traits)
    let descriptor = base.fontDescriptor.withSymbolicTraits(combined)
    return NSFont(descriptor: descriptor, size: base.pointSize) ?? base
  }

  private func shift(_ range: NSRange, by offset: Int) -> NSRange {
    NSRange(location: range.location + offset, length: range.length)
  }

  private func overlaps(_ range: NSRange, _ existing: [NSRange]) -> Bool {
    existing.contains { NSIntersectionRange($0, range).length > 0 }
  }

  private func intersects(selection: NSRange, range: NSRange) -> Bool {
    guard isEditable, selection.location != NSNotFound else { return false }
    return selection.location >= range.location && selection.location <= NSMaxRange(range)
  }
}

/// Computes the natural rendered height for a read-only Markdown text view at a fixed width.
extension MarkdownTextView {
  func fittedHeight(forWidth width: CGFloat) -> CGFloat {
    guard let layoutManager, let textContainer else { return 24 }
    frame = NSRect(x: 0, y: 0, width: width, height: 10)
    textContainer.containerSize = NSSize(width: max(width - textContainerInset.width * 2, 1), height: .greatestFiniteMagnitude)
    layoutManager.ensureLayout(for: textContainer)
    let used = layoutManager.usedRect(for: textContainer)
    return ceil(used.height + textContainerInset.height * 2)
  }
}
