import AppKit
import Foundation

/// AppKit color parsed from a Linear/GitHub hex color string.
extension NSColor {
  /// Creates a color from a hex string such as `#FF5500`, falling back to secondary label color.
  convenience init(linearHex hex: String) {
    var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if digits.hasPrefix("#") {
      digits.removeFirst()
    }
    var value: UInt64 = 0
    guard digits.count == 6, Scanner(string: digits).scanHexInt64(&value) else {
      self.init(calibratedWhite: 0.5, alpha: 1)
      return
    }
    self.init(
      srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
      green: CGFloat((value >> 8) & 0xFF) / 255,
      blue: CGFloat(value & 0xFF) / 255,
      alpha: 1
    )
  }
}

/// Linear project option used by the issue creator.
struct LinearProjectOption: Identifiable, Equatable {
  /// Stable Linear project identifier.
  let id: String

  /// Human-readable project name.
  let name: String

  /// IDs of the Linear teams this project belongs to.
  let teamIDs: [String]

  /// Compact menu label for pickers.
  var label: String {
    name
  }
}

/// Linear cycle option used by the issue creator.
struct LinearCycleOption: Identifiable, Equatable {
  /// Stable Linear cycle identifier.
  let id: String

  /// Linear cycle number within the team.
  let number: Int

  /// Optional human-readable cycle name.
  let name: String

  /// Compact menu label for pickers.
  var label: String {
    name.isEmpty ? "Cycle \(number)" : "Cycle \(number) - \(name)"
  }
}

/// Linear issue label option used by the issue creator.
struct LinearLabelOption: Identifiable, Equatable {
  /// Stable Linear label identifier.
  let id: String

  /// Human-readable label name.
  let name: String

  /// Linear label color as a hex string such as `#FF5500`.
  let color: String

  /// Compact menu label for pickers.
  var label: String {
    name
  }
}

/// Linear project milestone option used by the issue creator.
struct LinearMilestoneOption: Identifiable, Equatable {
  /// Stable Linear milestone identifier.
  let id: String

  /// Human-readable milestone name.
  let name: String

  /// Compact menu label for pickers.
  var label: String {
    name
  }
}
