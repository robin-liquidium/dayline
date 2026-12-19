import AppKit

/// Shared typography and behavior configuration for Dayline's native AppKit Markdown view.
struct DaylineMarkdownStyle {
  static let hiddenMarkerFontSize: CGFloat = 0.01

  let compact: Bool
  let bodyFont: NSFont
  let headingMultipliers: [CGFloat]
  let headingTopSpacingEm: [CGFloat]
  let paragraphSpacingFactor: CGFloat
  let lineHeightExtraSpacing: CGFloat
  let listIndentPerLevel: CGFloat
  let listExtraLineHeight: CGFloat
  let blockquoteExtraLineHeight: CGFloat
  let codeFontScale: CGFloat
  let codeBlockIndent: CGFloat
  let textInsets: NSSize
  let continuousSpellChecking: Bool

  static func configuration(compact: Bool, disableSpellChecking: Bool = false) -> DaylineMarkdownStyle {
    let bodySize: CGFloat = compact ? 13 : 14
    return DaylineMarkdownStyle(
      compact: compact,
      bodyFont: NSFont.systemFont(ofSize: bodySize),
      headingMultipliers: compact
        ? [1.45, 1.3, 1.15, 1.05, 1, 1]
        : [1.75, 1.45, 1.2, 1.1, 1, 1],
      headingTopSpacingEm: compact
        ? [0.4, 0.35, 0.3, 0.25, 0.2, 0.2]
        : [0.55, 0.45, 0.35, 0.3, 0.25, 0.25],
      paragraphSpacingFactor: compact ? 0.12 : 0.18,
      lineHeightExtraSpacing: 2,
      listIndentPerLevel: compact ? 10 : 12,
      listExtraLineHeight: 1,
      blockquoteExtraLineHeight: 2,
      codeFontScale: 0.95,
      codeBlockIndent: compact ? 8 : 12,
      textInsets: compact ? NSSize(width: 0, height: 2) : NSSize(width: 4, height: 8),
      continuousSpellChecking: !compact && !disableSpellChecking
    )
  }
}
