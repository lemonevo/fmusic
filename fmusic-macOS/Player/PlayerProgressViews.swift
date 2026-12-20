//
//  PlayerProgressViews.swift
//  fmusic-macOS
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program.  If not, see <http://www.gnu.org/licenses/>.
//

import AppKit
import CoreMedia
import fmusicKit

// MARK: - SeekTrackView

/// Click/drag seek bar matching the behaviour of the Catalyst `SeekableTimeSlider`.
/// Top-lit inner glow for the glass capsule. Decorative only; it must never
/// intercept the player controls underneath it.
final class GlassSheenView: NSView {
  private let gradient = CAGradientLayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerRadius = PlayerBarViewController.capsuleHeight / 2
    layer?.masksToBounds = true
    gradient.locations = [0, 0.42, 0.72, 1]
    gradient.startPoint = CGPoint(x: 0.5, y: 1)
    gradient.endPoint = CGPoint(x: 0.5, y: 0)
    layer?.addSublayer(gradient)
    apply(style: GlassStyleManager.configuration)
  }

  required init?(coder: NSCoder) {
    nil
  }

  func apply(style: GlassStyleConfiguration) {
    gradient.colors = [
      NSColor.white.withAlphaComponent(style.sheenTopAlpha).cgColor,
      NSColor.white.withAlphaComponent(style.sheenMidAlpha).cgColor,
      NSColor.clear.cgColor,
      NSColor.white.withAlphaComponent(style.sheenMidAlpha * 0.5).cgColor,
    ]
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.cornerRadius = bounds.height / 2
    gradient.frame = bounds
    CATransaction.commit()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class SeekTrackView: NSView {
  var onScrub: ((CGFloat) -> Void)?
  var onStep: ((TimeInterval) -> Void)?
  var durationProvider: (() -> TimeInterval)?
  var currentFraction: CGFloat = 0

  private var isHovered = false
  private var isDragging = false

  override var acceptsFirstResponder: Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero,
        options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
        owner: self,
        userInfo: nil
      )
    )
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .pointingHand)
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    updateHoverTooltip(for: event)
    needsDisplay = true
  }

  override func mouseMoved(with event: NSEvent) {
    updateHoverTooltip(for: event)
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    toolTip = L10n.tr("Seek")
    if !isDragging { needsDisplay = true }
  }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 123: // Left Arrow
      onStep?(-5)
    case 124: // Right Arrow
      onStep?(5)
    default:
      super.keyDown(with: event)
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    // 8 pt line; hover/drag slightly brightens the soft track.
    let bar = NSRect(x: 0, y: 0, width: bounds.width, height: 8)
    let alpha: CGFloat = isDragging ? 0.30 : (isHovered ? 0.24 : 0.18)
    NSColor.secondaryLabelColor.withAlphaComponent(alpha).setFill()
    NSBezierPath(roundedRect: bar, xRadius: 4, yRadius: 4).fill()
  }

  override func mouseDown(with event: NSEvent) {
    isDragging = true
    needsDisplay = true
    report(event)
    // Track the drag until mouse-up.
    while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      if next.type == .leftMouseDragged {
        report(next)
      } else {
        break
      }
    }
    isDragging = false
    needsDisplay = true
  }

  private func report(_ event: NSEvent) {
    guard bounds.width > 0 else { return }
    let x = convert(event.locationInWindow, from: nil).x
    let fraction = min(max(x / bounds.width, 0), 1)
    updateHoverTooltip(for: event)
    onScrub?(fraction)
  }

  private func updateHoverTooltip(for event: NSEvent) {
    let duration = durationProvider?() ?? 0
    guard bounds.width > 0, duration.isFinite, duration > 0 else {
      toolTip = L10n.tr("Seek")
      return
    }
    let x = convert(event.locationInWindow, from: nil).x
    let fraction = min(max(x / bounds.width, 0), 1)
    let hovered = ClockTime(timeInSeconds: Int(Double(fraction) * duration)).asShortString()
    let total = ClockTime(timeInSeconds: Int(duration)).asShortString()
    toolTip = "\(hovered) / \(total)"
  }

  // MARK: - Accessibility

  override func isAccessibilityElement() -> Bool { true }

  override func accessibilityRole() -> NSAccessibility.Role? { .slider }

  override func accessibilityLabel() -> String? { L10n.tr("Seek") }

  override func accessibilityMinValue() -> Any? { 0.0 }

  override func accessibilityMaxValue() -> Any? {
    let duration = durationProvider?() ?? 0
    return duration.isFinite && duration > 0 ? duration : 0.0
  }

  override func accessibilityValue() -> Any? {
    let duration = durationProvider?() ?? 0
    guard duration.isFinite, duration > 0 else { return 0.0 }
    return Double(currentFraction) * duration
  }

  override func accessibilityPerformIncrement() -> Bool {
    onStep?(5)
    return true
  }

  override func accessibilityPerformDecrement() -> Bool {
    onStep?(-5)
    return true
  }
}
