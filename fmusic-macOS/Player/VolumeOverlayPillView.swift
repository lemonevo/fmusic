//
//  VolumeOverlayPillView.swift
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

// MARK: - VolumeOverlayPillView

/// Apple Music macOS 26 style inline expanding volume pill: a crisp rounded
/// capsule overlaying the right side of the player bar with a thumb-less scrub
/// bar on the left and a dynamic mute/unmute speaker button on the right.
@MainActor
final class VolumeOverlayPillView: NSView {
  var onVolumeChange: ((Float) -> Void)?
  var onSpeakerClick: (() -> Void)?

  private let backdropView = NSView()
  private var glassView: NSView?
  private let tintOverlayLayer = CALayer()
  private let scrubBar = VolumeScrubBar()
  private let speakerButton = NSButton()
  private var scrubBarWidthConstraint: NSLayoutConstraint?
  private var currentVolume: Float = 0.5

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false
    layer?.shadowColor = NSColor.black.cgColor
    layer?.shadowOpacity = 0.12
    layer?.shadowRadius = 8
    layer?.shadowOffset = CGSize(width: 0, height: -1)

    backdropView.wantsLayer = true
    backdropView.layer?.cornerRadius = 22
    backdropView.layer?.cornerCurve = .continuous
    backdropView.layer?.masksToBounds = true
    backdropView.layer?.borderWidth = 0.5
    backdropView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(backdropView)

    let glass: NSView
    if #available(macOS 26.0, *) {
      let effect = NSGlassEffectView()
      effect.style = .regular
      effect.cornerRadius = 22
      glass = effect
    } else {
      let visual = NSVisualEffectView()
      visual.material = .popover
      visual.blendingMode = .withinWindow
      visual.state = .active
      visual.wantsLayer = true
      visual.layer?.cornerRadius = 22
      visual.layer?.masksToBounds = true
      glass = visual
    }
    glass.translatesAutoresizingMaskIntoConstraints = false
    glassView = glass
    backdropView.addSubview(glass)

    tintOverlayLayer.cornerRadius = 22
    tintOverlayLayer.cornerCurve = .continuous
    backdropView.layer?.addSublayer(tintOverlayLayer)

    scrubBar.translatesAutoresizingMaskIntoConstraints = false
    scrubBar.onScrub = { [weak self] value in
      self?.onVolumeChange?(value)
    }
    backdropView.addSubview(scrubBar)

    speakerButton.isBordered = false
    speakerButton.bezelStyle = .regularSquare
    speakerButton.imagePosition = .imageOnly
    speakerButton.contentTintColor = .labelColor
    speakerButton.target = self
    speakerButton.action = #selector(speakerPressed)
    speakerButton.toolTip = L10n.tr("Volume")
    speakerButton.translatesAutoresizingMaskIntoConstraints = false
    backdropView.addSubview(speakerButton)

    let scrubWidth = scrubBar.widthAnchor.constraint(equalToConstant: 91)
    scrubBarWidthConstraint = scrubWidth
    NSLayoutConstraint.activate([
      backdropView.topAnchor.constraint(equalTo: topAnchor),
      backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
      backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
      backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

      glass.topAnchor.constraint(equalTo: backdropView.topAnchor),
      glass.leadingAnchor.constraint(equalTo: backdropView.leadingAnchor),
      glass.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor),
      glass.bottomAnchor.constraint(equalTo: backdropView.bottomAnchor),

      // Center aligns 1:1 with the collapsed volumeIcon inside the player bar.
      speakerButton.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor, constant: -11),
      speakerButton.centerYAnchor.constraint(equalTo: backdropView.centerYAnchor),
      speakerButton.widthAnchor.constraint(equalToConstant: 28),
      speakerButton.heightAnchor.constraint(equalToConstant: 28),

      scrubBar.trailingAnchor.constraint(equalTo: speakerButton.leadingAnchor, constant: -10),
      scrubBar.centerYAnchor.constraint(equalTo: backdropView.centerYAnchor),
      scrubWidth,
      scrubBar.heightAnchor.constraint(equalToConstant: 24),
    ])

    applyAppearance()
    setVolume(currentVolume)
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appearanceDidChange),
      name: .macAppearanceChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appearanceDidChange),
      name: .macGlassStyleChanged,
      object: nil
    )
  }

  required init?(coder: NSCoder) {
    nil
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  func setExpandedWidth(_ width: CGFloat) {
    // Reserve 16 pt left margin, 10 pt gap, 28 pt speaker, 11 pt right margin.
    scrubBarWidthConstraint?.constant = max(48, width - 65)
  }

  func setScrubBarAlpha(_ alpha: CGFloat) {
    scrubBar.alphaValue = alpha
  }

  func animateScrubBarAlpha(to alpha: CGFloat) {
    scrubBar.animator().alphaValue = alpha
  }

  func setVolume(_ volume: Float) {
    let clamped = min(max(volume, 0), 1)
    currentVolume = clamped
    scrubBar.value = CGFloat(clamped)
    let symbol: String
    if clamped <= 0.001 {
      symbol = "speaker.slash.fill"
    } else if clamped < 0.34 {
      symbol = "speaker.wave.1.fill"
    } else if clamped < 0.67 {
      symbol = "speaker.wave.2.fill"
    } else {
      symbol = "speaker.wave.3.fill"
    }
    speakerButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
  }

  @objc
  private func speakerPressed() {
    onSpeakerClick?()
  }

  @objc
  private func appearanceDidChange() {
    applyAppearance()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyAppearance()
  }

  override func layout() {
    super.layout()
    let radius = bounds.height / 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    backdropView.layer?.cornerRadius = radius
    tintOverlayLayer.frame = backdropView.bounds
    tintOverlayLayer.cornerRadius = radius
    if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
      glass.cornerRadius = radius
    } else {
      glassView?.layer?.cornerRadius = radius
    }
    layer?.shadowPath = CGPath(
      roundedRect: bounds,
      cornerWidth: radius,
      cornerHeight: radius,
      transform: nil
    )
    CATransaction.commit()
  }

  private func applyAppearance() {
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let style = GlassStyleManager.configuration
    if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
      glass.style = style.material == .clear ? .clear : .regular
      glass.tintColor = isDark
        ? NSColor.black.withAlphaComponent(0.24)
        : NSColor.black.withAlphaComponent(0.06)
    }
    glassView?.alphaValue = min(1.0, style.glassAlpha + 0.06)
    // Subtle darker glass tint so the volume pill sits one shade deeper than the
    // parent Liquid Glass player bar instead of looking flat white or identical.
    tintOverlayLayer.backgroundColor = isDark
      ? NSColor.black.withAlphaComponent(0.16).cgColor
      : NSColor.black.withAlphaComponent(0.055).cgColor
    backdropView.layer?.backgroundColor = NSColor.clear.cgColor
    backdropView.layer?.borderColor = isDark
      ? NSColor.white.withAlphaComponent(0.14).cgColor
      : NSColor.black.withAlphaComponent(0.10).cgColor
    layer?.shadowOpacity = isDark ? 0.30 : 0.10
    scrubBar.needsDisplay = true
  }
}

private final class VolumeScrubBar: NSView {
  var onScrub: ((Float) -> Void)?
  var value: CGFloat = 0.5 {
    didSet { needsDisplay = true }
  }

  private let barHeight: CGFloat = 8

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .pointingHand)
  }

  override func draw(_ dirtyRect: NSRect) {
    let y = (bounds.height - barHeight) / 2
    let trackRect = NSRect(x: 0, y: y, width: bounds.width, height: barHeight)
    let radius = barHeight / 2
    let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)

    NSGraphicsContext.saveGraphicsState()
    trackPath.addClip()
    NSColor.labelColor.withAlphaComponent(0.18).setFill()
    trackRect.fill()

    let fillWidth = max(0, min(bounds.width, bounds.width * value))
    if fillWidth > 0.5 {
      let fillRect = NSRect(x: 0, y: y, width: fillWidth, height: barHeight)
      NSColor.labelColor.setFill()
      fillRect.fill()
    }
    NSGraphicsContext.restoreGraphicsState()
  }

  override func mouseDown(with event: NSEvent) {
    report(event)
    while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      if next.type == .leftMouseDragged {
        report(next)
      } else {
        break
      }
    }
  }

  override func scrollWheel(with event: NSEvent) {
    let delta = Float(event.scrollingDeltaY) * 0.01
    guard abs(delta) > 0.0005 else { return }
    let next = min(max(Float(value) + delta, 0), 1)
    value = CGFloat(next)
    onScrub?(next)
  }

  private func report(_ event: NSEvent) {
    guard bounds.width > 0 else { return }
    let x = convert(event.locationInWindow, from: nil).x
    let fraction = min(max(Float(x / bounds.width), 0), 1)
    value = CGFloat(fraction)
    onScrub?(fraction)
  }
}
