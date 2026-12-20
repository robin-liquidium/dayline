import AppKit
import Foundation
import QuartzCore
import Testing

/// Reusable offscreen AppKit test host for fast, non-blocking headless UI tests.
///
/// Hosts real `NSViewController`s and `NSWindow`s in an offscreen buffered window without ever
/// calling `makeKeyAndOrderFront` or `NSApp.activate`, so `view.window != nil`, coordinate
/// conversion, responder chains, layout passes, and bitmap rendering work with zero focus stealing
/// or mouse/keyboard disruption.
@MainActor
final class HeadlessWindowHost {
  let window: NSWindow
  let rootView: NSView
  private let ownedWindow: Bool
  private let retainedViewController: NSViewController?

  /// Parks an offscreen borderless window around a view controller so `view.window != nil`
  /// and the controller stays retained for target/action callbacks.
  init(
    viewController: NSViewController,
    size: NSSize,
    appearance: NSAppearance.Name = .aqua
  ) {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    window.contentViewController = viewController
    viewController.view.frame = NSRect(origin: .zero, size: size)
    self.window = window
    self.rootView = viewController.view
    self.ownedWindow = true
    self.retainedViewController = viewController
    layout()
  }

  /// Wraps an existing controller-owned `NSWindow` (such as Settings or an editor) offscreen.
  init(
    existingWindow: NSWindow,
    appearance: NSAppearance.Name = .aqua
  ) throws {
    _ = NSApplication.shared
    existingWindow.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    existingWindow.appearance = NSAppearance(named: appearance)
    self.window = existingWindow
    self.rootView = try #require(existingWindow.contentView)
    self.ownedWindow = false
    self.retainedViewController = nil
    layout()
  }

  deinit {
    MainActor.assumeIsolated {
      close()
    }
  }

  func close() {
    window.orderOut(nil)
    if ownedWindow {
      window.contentViewController = nil
    }
  }

  func setAppearance(_ appearance: NSAppearance.Name) {
    window.appearance = NSAppearance(named: appearance)
    layout()
  }

  func layout() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    window.layoutIfNeeded()
    rootView.layoutSubtreeIfNeeded()
    CATransaction.commit()
  }

  /// Walks visible subviews and verifies finite geometry and containment:
  /// - Views outside scroll clip views must stay within `rootView.bounds`.
  /// - Views inside an `NSScrollView`'s document view must stay within the document's bounds,
  ///   and when the scroll view has no horizontal scroller, must also stay within `rootView`'s
  ///   horizontal width.
  func assertLayoutInvariants(
    tolerance: CGFloat = 1.0,
    fileID: String = #fileID,
    filePath: String = #filePath,
    line: Int = #line,
    column: Int = #column
  ) {
    layout()
    let sourceLocation = SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
    let rootBounds = rootView.bounds
    #expect(rootBounds.width > 0 && rootBounds.height > 0, "Root view must have non-zero size", sourceLocation: sourceLocation)

    func walk(_ view: NSView, clipDocument: NSView?, checkHorizontalAgainstRoot: Bool) {
      guard !view.isHidden else { return }
      let frame = view.frame
      #expect(
        frame.origin.x.isFinite && frame.origin.y.isFinite && frame.size.width.isFinite && frame.size.height.isFinite,
        "View \(type(of: view)) (\(view.accessibilityIdentifier())) has non-finite frame \(frame)",
        sourceLocation: sourceLocation
      )
      #expect(
        frame.size.width >= 0 && frame.size.height >= 0,
        "View \(type(of: view)) (\(view.accessibilityIdentifier())) has negative size \(frame.size)",
        sourceLocation: sourceLocation
      )

      if view !== rootView && frame.size.width > 0 && frame.size.height > 0 {
        if let doc = clipDocument {
          if view !== doc {
            let rectInDoc = view.convert(view.bounds, to: doc)
            let docBounds = doc.bounds
            #expect(
              rectInDoc.minX >= docBounds.minX - tolerance &&
              rectInDoc.maxX <= docBounds.maxX + tolerance &&
              rectInDoc.minY >= docBounds.minY - tolerance &&
              rectInDoc.maxY <= docBounds.maxY + tolerance,
              "View \(type(of: view)) (\(view.accessibilityIdentifier())) overflows scroll document bounds: \(rectInDoc) vs \(docBounds)",
              sourceLocation: sourceLocation
            )
          }
          if checkHorizontalAgainstRoot {
            let rectInRoot = view.convert(view.bounds, to: rootView)
            #expect(
              rectInRoot.minX >= rootBounds.minX - tolerance &&
              rectInRoot.maxX <= rootBounds.maxX + tolerance,
              "View \(type(of: view)) (\(view.accessibilityIdentifier())) overflows root width: \(rectInRoot) vs \(rootBounds)",
              sourceLocation: sourceLocation
            )
          }
        } else {
          let rectInRoot = view.convert(view.bounds, to: rootView)
          #expect(
            rectInRoot.minX >= rootBounds.minX - tolerance &&
            rectInRoot.maxX <= rootBounds.maxX + tolerance &&
            rectInRoot.minY >= rootBounds.minY - tolerance &&
            rectInRoot.maxY <= rootBounds.maxY + tolerance,
            "View \(type(of: view)) (\(view.accessibilityIdentifier())) overflows root bounds: \(rectInRoot) vs \(rootBounds)",
            sourceLocation: sourceLocation
          )
        }
      }

      if let clipView = view as? NSClipView, let docView = clipView.documentView {
        let horizontalScroll = (clipView.enclosingScrollView?.hasHorizontalScroller) ?? false
        walk(docView, clipDocument: docView, checkHorizontalAgainstRoot: !horizontalScroll)
        return
      }

      for sub in view.subviews {
        walk(sub, clipDocument: clipDocument, checkHorizontalAgainstRoot: checkHorizontalAgainstRoot)
      }
    }

    walk(rootView, clipDocument: nil, checkHorizontalAgainstRoot: false)
  }

  /// Renders `rootView` offscreen into an sRGB bitmap without touching the desktop or focus.
  /// If `HEADLESS_SNAPSHOT_DIR` is set in the environment, also writes `<name>.png` for visual QA.
  @discardableResult
  func renderOffscreenSnapshot(named name: String? = nil) throws -> NSBitmapImageRep {
    layout()
    let bounds = rootView.bounds
    #expect(bounds.width > 0 && bounds.height > 0)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let rep = try #require(rootView.bitmapImageRepForCachingDisplay(in: bounds))
    rep.size = bounds.size
    rootView.cacheDisplay(in: bounds, to: rep)

    let normalized = rep.converting(to: .sRGB, renderingIntent: .default) ?? rep
    let pngData = try #require(normalized.representation(using: .png, properties: [:]))
    #expect(pngData.count > 256, "Rendered snapshot PNG should contain non-trivial image data")

    if let name,
       let rawDir = ProcessInfo.processInfo.environment["HEADLESS_SNAPSHOT_DIR"],
       !rawDir.isEmpty {
      let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true)
      try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
      let fileURL = dirURL.appendingPathComponent("\(name).png")
      try pngData.write(to: fileURL, options: .atomic)
    }

    return normalized
  }

  func findView(identifier: String) -> NSView? {
    Self.findView(in: rootView, identifier: identifier)
  }

  /// Flushes coalesced `DispatchQueue.main.async` store notifications and re-runs layout.
  /// Must be `async` because `@MainActor` tests execute on `DispatchQueue.main`.
  func flushMainQueue() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        continuation.resume()
      }
    }
    layout()
  }

  /// Triggers a control or custom accessibility element without stealing focus or moving the cursor.
  @discardableResult
  func press(identifier: String) async throws -> Bool {
    let view = try #require(findView(identifier: identifier))
    let ok: Bool
    if let control = view as? NSControl, let action = control.action {
      ok = control.sendAction(action, to: control.target)
    } else {
      ok = view.accessibilityPerformPress()
    }
    await flushMainQueue()
    return ok
  }

  func findStaticText(equalTo value: String) -> NSTextField? {
    Self.findStaticText(in: rootView, equalTo: value)
  }

  func windowCenter(of view: NSView) -> NSPoint {
    let localCenter = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
    return view.convert(localCenter, to: nil)
  }

  static func findView(in root: NSView, identifier: String) -> NSView? {
    if root.accessibilityIdentifier() == identifier {
      return root
    }
    for sub in root.subviews {
      if let found = findView(in: sub, identifier: identifier) {
        return found
      }
    }
    return nil
  }

  static func findStaticText(in root: NSView, equalTo value: String) -> NSTextField? {
    if let tf = root as? NSTextField, tf.stringValue == value {
      return tf
    }
    for sub in root.subviews {
      if let found = findStaticText(in: sub, equalTo: value) {
        return found
      }
    }
    return nil
  }
}
