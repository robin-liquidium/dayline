import AppKit
@testable import Dayline
import Testing

@MainActor
struct MarkdownRenderingIntegrationTests {
  init() {
    _ = NSApplication.shared
  }

  @Test func noteEditorUsesProductionFont() throws {
    let store = StatusStore(mockData: MockData.make())
    let controller = NoteEditorWindowController(store: store, request: .existing("mock-note-1"), onClose: {})
    let textView = controller.textView
    #expect(textView.textStorage?.string.hasPrefix("Landing page ideas") == true)
    let font = try #require(textView.font)
    #expect(font.familyName == NoteEditorAppearance.bodyFont.familyName)
    #expect(font.pointSize == NoteEditorAppearance.bodyFont.pointSize)
  }

  @Test func complexMarkdownUsesNativeRenderedSemanticsWithoutLosingUnicode() throws {
    let source = """
    Plain *italic words* and **bold words** remain visible.

    * First bullet with *nested emphasis*
    * Second bullet keeps emoji 🚀 and café.
    """
    let style = DaylineMarkdownStyle.configuration(compact: false)
    let textView = MarkdownTextView(style: style, isEditable: true)
    textView.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
    textView.setMarkdown(source)

    let rendered = try #require(textView.textStorage)
    #expect(rendered.string == source)

    let sourceNSString = source as NSString
    let bodyFont = try #require(rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
    #expect(bodyFont.pointSize == NoteEditorAppearance.bodyFont.pointSize)
    #expect(bodyFont.familyName == NoteEditorAppearance.bodyFont.familyName)

    let italicContent = sourceNSString.range(of: "italic words")
    let italicFont = try #require(rendered.attribute(.font, at: italicContent.location, effectiveRange: nil) as? NSFont)
    #expect(italicFont.fontDescriptor.symbolicTraits.contains(.italic))

    let boldContent = sourceNSString.range(of: "bold words")
    let boldFont = try #require(rendered.attribute(.font, at: boldContent.location, effectiveRange: nil) as? NSFont)
    #expect(boldFont.fontDescriptor.symbolicTraits.contains(.bold))

    let italicMarker = sourceNSString.range(of: "*italic words*")
    let hiddenMarkerFont = try #require(rendered.attribute(.font, at: italicMarker.location, effectiveRange: nil) as? NSFont)
    #expect(hiddenMarkerFont.pointSize == DaylineMarkdownStyle.hiddenMarkerFontSize)

    let firstBullet = sourceNSString.range(of: "* First bullet")
    #expect(rendered.attribute(
      .bulletListMarker,
      at: firstBullet.location,
      effectiveRange: nil
    ) as? Bool == true)
    let bulletStyle = try #require(
      rendered.attribute(.paragraphStyle, at: firstBullet.location + 2, effectiveRange: nil) as? NSParagraphStyle
    )
    #expect(bulletStyle.firstLineHeadIndent > 0)
    #expect(bulletStyle.headIndent > bulletStyle.firstLineHeadIndent)
  }
}
