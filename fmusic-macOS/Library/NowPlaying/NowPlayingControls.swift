//
//  NowPlayingControls.swift
//  fmusic-macOS
//
//  Full-window Now Playing page, ported from the Catalyst `PopupPlayerVC` /
//  `LargeCurrentlyPlayingPlayerView` (always dark, artwork coloured gradient,
//  chevron + volume chrome, artwork/details/progress/transport column, lyrics
//  column, favourite/options and the bottom-right utility cluster).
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
import CoreImage
import CoreMedia
import fmusicKit

// MARK: - LiquidGlassCapsuleView

/// Apple Music style Liquid Glass capsule over rich dark media backgrounds:
/// uses macOS 26 `NSGlassEffectView` (`.clear` style for bright translucent refraction
/// rather than dark muted `.regular`) topped with an anisotropic white specular rim
/// (brightest on the top & bottom curves, softer on the sides) and a subtle ambient
/// shadow so the capsule stays luminous whether the window is focused or unfocused.
@MainActor
final class LiquidGlassCapsuleView: NSView {
  let contentContainer = NSView()
  private let cornerRadius: CGFloat
  private let backdropView: NSView
  private let sheenLayer = CAGradientLayer()
  private let rimGradientLayer = CAGradientLayer()
  private let rimMaskLayer = CAShapeLayer()

  init(cornerRadius: CGFloat) {
    self.cornerRadius = cornerRadius
    if #available(macOS 26.0, *) {
      let glass = NSGlassEffectView()
      glass.style = .clear
      glass.tintColor = NSColor.white.withAlphaComponent(0.10)
      glass.cornerRadius = cornerRadius
      backdropView = glass
    } else {
      let effect = NSVisualEffectView()
      effect.material = .popover
      effect.blendingMode = .withinWindow
      effect.state = .active
      effect.wantsLayer = true
      effect.layer?.cornerRadius = cornerRadius
      effect.layer?.masksToBounds = true
      backdropView = effect
    }
    super.init(frame: .zero)

    wantsLayer = true
    layer?.masksToBounds = false
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.26
    layer?.shadowRadius = 10
    layer?.shadowOffset = CGSize(width: 0, height: -2)

    backdropView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(backdropView)

    // Subtle inner top-to-bottom glass sheen so the capsule reads as luminous curved glass.
    sheenLayer.colors = [
      NSColor.white.withAlphaComponent(0.16).cgColor,
      NSColor.white.withAlphaComponent(0.05).cgColor,
      NSColor.white.withAlphaComponent(0.02).cgColor,
      NSColor.white.withAlphaComponent(0.10).cgColor,
    ]
    sheenLayer.locations = [0.0, 0.35, 0.72, 1.0]
    sheenLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
    sheenLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
    sheenLayer.cornerRadius = cornerRadius
    sheenLayer.masksToBounds = true
    layer?.addSublayer(sheenLayer)

    // Anisotropic Liquid Glass specular rim: bright silver-white on top & bottom edges,
    // softer along the horizontal mid-section, matching Apple Music's Tahoe pills.
    rimGradientLayer.colors = [
      NSColor.white.withAlphaComponent(0.75).cgColor,
      NSColor.white.withAlphaComponent(0.22).cgColor,
      NSColor.white.withAlphaComponent(0.20).cgColor,
      NSColor.white.withAlphaComponent(0.62).cgColor,
    ]
    rimGradientLayer.locations = [0.0, 0.36, 0.66, 1.0]
    rimGradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
    rimGradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
    rimMaskLayer.fillColor = NSColor.clear.cgColor
    rimMaskLayer.strokeColor = NSColor.white.cgColor
    rimMaskLayer.lineWidth = 1.0
    rimGradientLayer.mask = rimMaskLayer
    layer?.addSublayer(rimGradientLayer)

    contentContainer.translatesAutoresizingMaskIntoConstraints = false
    addSubview(contentContainer)

    NSLayoutConstraint.activate([
      backdropView.topAnchor.constraint(equalTo: topAnchor),
      backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
      backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
      backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

      contentContainer.topAnchor.constraint(equalTo: topAnchor),
      contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
      contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
      contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func layout() {
    super.layout()
    let b = bounds
    guard b.width > 0, b.height > 0 else { return }
    let radius = min(cornerRadius, b.height / 2)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    sheenLayer.frame = b
    sheenLayer.cornerRadius = radius
    rimGradientLayer.frame = b
    let strokeRect = b.insetBy(dx: 0.5, dy: 0.5)
    rimMaskLayer.frame = b
    rimMaskLayer.path = CGPath(
      roundedRect: strokeRect,
      cornerWidth: max(0, radius - 0.5),
      cornerHeight: max(0, radius - 0.5),
      transform: nil
    )
    layer?.shadowPath = CGPath(
      roundedRect: b,
      cornerWidth: radius,
      cornerHeight: radius,
      transform: nil
    )
    CATransaction.commit()
  }
}

// MARK: - GlassPillButton

/// Borderless icon button hosted inside a Liquid Glass pill, with a soft circular
/// hover/press highlight and an Apple Music style bright white active disc state.
@MainActor
final class GlassPillButton: NSButton {
  private var isHovered = false

  var isActivePill = false {
    didSet { updateFill() }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = true
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func layout() {
    super.layout()
    layer?.cornerRadius = min(bounds.width, bounds.height) / 2
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    updateFill()
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    updateFill()
  }

  override func mouseDown(with event: NSEvent) {
    layer?.backgroundColor = isActivePill
      ? NSColor.white.withAlphaComponent(0.82).cgColor
      : NSColor.white.withAlphaComponent(0.28).cgColor
    super.mouseDown(with: event)
    updateFill()
  }

  private func updateFill() {
    if isActivePill {
      layer?.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
      contentTintColor = NSColor(srgbRed: 0.14, green: 0.14, blue: 0.15, alpha: 1)
    } else {
      layer?.backgroundColor = isHovered
        ? NSColor.white.withAlphaComponent(0.16).cgColor
        : NSColor.clear.cgColor
      contentTintColor = .white
    }
  }
}

// MARK: - NowPlayingModeTogglePill

/// Apple Music macOS 26 Tahoe style bottom-right Liquid Glass sliding switcher
/// between Lyrics (`quote.bubble`) and Queue (`list.bullet`), with a bright
/// circular sliding thumb that springs and stretches smoothly across segments.
@MainActor
final class NowPlayingModeTogglePill: NSView {
  var onSelectQueue: ((Bool) -> Void)?

  private let capsule = LiquidGlassCapsuleView(cornerRadius: 18)
  private let thumbHostView = NSView()
  private let thumbLayer = CALayer()
  private let lyricsButton = SegmentToggleButton()
  private let queueButton = SegmentToggleButton()

  private(set) var isQueueSelected = false

  private let thumbInset: CGFloat = 3
  private let thumbDiameter: CGFloat = 30
  private let activeIconTint = NSColor(srgbRed: 0.24, green: 0.24, blue: 0.26, alpha: 1)

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    buildUI()
  }

  required init?(coder: NSCoder) {
    nil
  }

  private func buildUI() {
    capsule.translatesAutoresizingMaskIntoConstraints = false
    addSubview(capsule)

    let content = capsule.contentContainer
    content.wantsLayer = true

    thumbHostView.wantsLayer = true
    thumbHostView.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(thumbHostView)

    thumbLayer.backgroundColor = NSColor(white: 0.94, alpha: 0.92).cgColor
    thumbLayer.cornerRadius = thumbDiameter / 2
    thumbLayer.borderWidth = 0.5
    thumbLayer.borderColor = NSColor.white.withAlphaComponent(0.60).cgColor
    thumbLayer.shadowColor = NSColor.black.cgColor
    thumbLayer.shadowOpacity = 0.16
    thumbLayer.shadowRadius = 4
    thumbLayer.shadowOffset = CGSize(width: 0, height: -1)
    thumbHostView.layer?.addSublayer(thumbLayer)

    configureButton(lyricsButton, action: #selector(lyricsPressed))
    configureButton(queueButton, action: #selector(queuePressed))

    content.addSubview(lyricsButton)
    content.addSubview(queueButton)

    NSLayoutConstraint.activate([
      capsule.topAnchor.constraint(equalTo: topAnchor),
      capsule.leadingAnchor.constraint(equalTo: leadingAnchor),
      capsule.trailingAnchor.constraint(equalTo: trailingAnchor),
      capsule.bottomAnchor.constraint(equalTo: bottomAnchor),

      thumbHostView.topAnchor.constraint(equalTo: content.topAnchor),
      thumbHostView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      thumbHostView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      thumbHostView.bottomAnchor.constraint(equalTo: content.bottomAnchor),

      lyricsButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: thumbInset),
      lyricsButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      lyricsButton.widthAnchor.constraint(equalToConstant: thumbDiameter),
      lyricsButton.heightAnchor.constraint(equalToConstant: thumbDiameter),

      queueButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -thumbInset),
      queueButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      queueButton.widthAnchor.constraint(equalToConstant: thumbDiameter),
      queueButton.heightAnchor.constraint(equalToConstant: thumbDiameter),
    ])

    applyIconStates()
  }

  private func configureButton(_ button: SegmentToggleButton, action: Selector) {
    button.isBordered = false
    button.bezelStyle = .regularSquare
    button.imagePosition = .imageOnly
    button.target = self
    button.action = action
    button.translatesAutoresizingMaskIntoConstraints = false
  }

  override func layout() {
    super.layout()
    let b = thumbHostView.bounds
    guard b.width > 0, b.height > 0 else { return }
    let diameter = min(thumbDiameter, b.height - thumbInset * 2)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    thumbLayer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    thumbLayer.cornerRadius = diameter / 2
    if thumbLayer.animation(forKey: "thumbSlide") == nil {
      thumbLayer.position = CGPoint(x: thumbCenterX(for: isQueueSelected, in: b), y: b.midY)
    }
    CATransaction.commit()
  }

  func setQueueSelected(_ selected: Bool, animated: Bool) {
    let changed = isQueueSelected != selected
    isQueueSelected = selected
    applyIconStates()

    let b = thumbHostView.bounds
    guard b.width > 0, b.height > 0 else { return }
    let targetX = thumbCenterX(for: selected, in: b)
    let targetPos = CGPoint(x: targetX, y: b.midY)
    let startX = thumbLayer.presentation()?.position.x ?? thumbLayer.position.x

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    thumbLayer.position = targetPos
    CATransaction.commit()

    guard changed, animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
      return
    }

    let slide = CASpringAnimation(keyPath: "position.x")
    slide.fromValue = startX
    slide.toValue = targetX
    slide.stiffness = 380
    slide.damping = 28
    slide.mass = 1.0
    slide.initialVelocity = 0
    slide.duration = slide.settlingDuration
    thumbLayer.add(slide, forKey: "thumbSlide")

    let stretchX = CAKeyframeAnimation(keyPath: "transform.scale.x")
    stretchX.values = [1.0, 1.18, 1.0]
    stretchX.keyTimes = [0.0, 0.42, 1.0]
    stretchX.timingFunctions = [
      CAMediaTimingFunction(name: .easeOut),
      CAMediaTimingFunction(name: .easeInEaseOut),
    ]
    stretchX.duration = 0.28
    thumbLayer.add(stretchX, forKey: "thumbStretchX")

    let squashY = CAKeyframeAnimation(keyPath: "transform.scale.y")
    squashY.values = [1.0, 0.94, 1.0]
    squashY.keyTimes = [0.0, 0.42, 1.0]
    squashY.timingFunctions = [
      CAMediaTimingFunction(name: .easeOut),
      CAMediaTimingFunction(name: .easeInEaseOut),
    ]
    squashY.duration = 0.28
    thumbLayer.add(squashY, forKey: "thumbSquashY")
  }

  private func thumbCenterX(for queueSelected: Bool, in bounds: CGRect) -> CGFloat {
    let radius = min(thumbDiameter, bounds.height - thumbInset * 2) / 2
    return queueSelected ? (bounds.width - thumbInset - radius) : (thumbInset + radius)
  }

  private func applyIconStates() {
    let lyricsSymbol = isQueueSelected ? "quote.bubble" : "quote.bubble.fill"
    let lyricsWeight: NSFont.Weight = isQueueSelected ? .medium : .semibold
    lyricsButton.image = NSImage(systemSymbolName: lyricsSymbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: lyricsWeight))
    lyricsButton.contentTintColor = isQueueSelected ? .white : activeIconTint
    lyricsButton.isSegmentSelected = !isQueueSelected

    queueButton.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: nil)?
      .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold))
    queueButton.contentTintColor = isQueueSelected ? activeIconTint : .white
    queueButton.isSegmentSelected = isQueueSelected
  }

  @objc
  private func lyricsPressed() {
    guard isQueueSelected else { return }
    onSelectQueue?(false)
  }

  @objc
  private func queuePressed() {
    guard !isQueueSelected else { return }
    onSelectQueue?(true)
  }
}

@MainActor
private final class SegmentToggleButton: NSButton {
  private var isHovered = false

  var isSegmentSelected = false {
    didSet { updateHighlight() }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = true
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func layout() {
    super.layout()
    layer?.cornerRadius = min(bounds.width, bounds.height) / 2
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
      owner: self,
      userInfo: nil
    ))
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    updateHighlight()
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    updateHighlight()
  }

  override func mouseDown(with event: NSEvent) {
    if !isSegmentSelected {
      layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }
    super.mouseDown(with: event)
    updateHighlight()
  }

  private func updateHighlight() {
    if isSegmentSelected {
      layer?.backgroundColor = NSColor.clear.cgColor
    } else {
      layer?.backgroundColor = isHovered
        ? NSColor.white.withAlphaComponent(0.14).cgColor
        : NSColor.clear.cgColor
    }
  }
}
