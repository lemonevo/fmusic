//
//  LyricsSidebarCellView.swift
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

// MARK: - LyricsGlyphView

@MainActor
private final class LyricsGlyphView: NSView {
  private let wave = LyricsWordWave()
  private let dim = CALayer()
  private let bright = CALayer()
  private let wipe = LyricsSyllableMaskLayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    bright.mask = wipe
    for child in [dim, bright, wave.layer] { layer?.addSublayer(child) }
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for child in [dim, bright, wave.layer] { child.frame = bounds }
    wipe.setFrameWithoutAnimation(bright.bounds)
    CATransaction.commit()
  }

  func reset() {
    wave.clear()
    dim.contents = nil
    bright.contents = nil
    wipe.reset()
  }

  func display(text: String, layout: LyricsTextLayout, size: CGSize, font: NSFont, scale: CGFloat,
               dark: Bool, syllables: [LyricsSyllableTiming], unsung: NSColor, sung: NSColor,
               raster: (NSColor) -> CGImage?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    reset()
    let rects = DesktopLyricsRenderer.maskRects(for: layout, syllables: syllables, height: size.height)
    let renders = DesktopLyricsRenderer.makeSyllableRenders(text: text, syllables: syllables,
      maskRects: rects, font: font, scale: scale, dim: unsung, bright: sung, dark: dark, kern: 0)
    if renders.isEmpty {
      dim.contents = raster(unsung)
      if !syllables.isEmpty {
        bright.contents = raster(sung)
        wipe.update(rects: rects)
      }
    } else {
      wave.install(renders, syllables: syllables,
                   groups: DesktopLyricsRenderer.motionGroups(text: text, syllables: syllables),
                   scale: scale, dark: dark)
    }
  }

  func apply(_ progress: [CGFloat]) {
    if wave.isEmpty { wipe.apply(progress: progress) }
    else { wave.apply(progress) }
  }
}

// MARK: - LyricsSidebarCellView

/// One lyric row centered vertically inside its stable row box:
/// blurred inactive raster (24 pt semibold) or sharp active dim+bright rasters (29 pt bold)
/// plus an optional translation label underneath.
@MainActor
final class LyricsSidebarCellView: NSTableCellView {
  /// The large Now Playing host is always dark; the inspector follows the window.
  var forcesDarkRaster = false

  private static let activeFontSize: CGFloat = 29
  private static let inactiveFontSize: CGFloat = 24
  private static let translationFontSize: CGFloat = 17
  private static let translationSpacing: CGFloat = 6

  private static func activeBrightColor(isDark: Bool) -> NSColor {
    isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) : NSColor(white: 0.32, alpha: 1)
  }

  private static func activeDimColor(isDark: Bool) -> NSColor {
    isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45) : NSColor(white: 0.32, alpha: 0.55)
  }

  private static func inactiveColor(isDark: Bool) -> NSColor {
    isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45) : NSColor(white: 0.5, alpha: 1)
  }

  private static func activeTranslationColor(isDark: Bool) -> NSColor {
    isDark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72) : NSColor(white: 0.34, alpha: 0.82)
  }

  private static func isDark(_ appearance: NSAppearance) -> Bool {
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
  }

  private static let blurContext = CIContext(options: nil)
  private static let rasterCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 240
    cache.totalCostLimit = 16 * 1024 * 1024
    return cache
  }()

  private let contentContainer = NSView()
  private let glyphView = LyricsGlyphView()
  private let translationLabel = NSTextField(wrappingLabelWithString: "")

  private var containerLeading: NSLayoutConstraint?
  private var containerTrailing: NSLayoutConstraint?
  private var glyphHeightConstraint: NSLayoutConstraint?
  private var translationTopConstraint: NSLayoutConstraint?
  private var isActiveLine = false

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.masksToBounds = false

    contentContainer.wantsLayer = true
    contentContainer.layer?.masksToBounds = false
    contentContainer.translatesAutoresizingMaskIntoConstraints = false

    glyphView.translatesAutoresizingMaskIntoConstraints = false
    translationLabel.isEditable = false
    translationLabel.isSelectable = false
    translationLabel.drawsBackground = false
    translationLabel.maximumNumberOfLines = 0
    translationLabel.lineBreakMode = .byWordWrapping
    translationLabel.cell?.wraps = true
    translationLabel.translatesAutoresizingMaskIntoConstraints = false

    contentContainer.addSubview(glyphView)
    contentContainer.addSubview(translationLabel)
    addSubview(contentContainer)

    let leading = contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22)
    let trailing = contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22)
    let glyphHeight = glyphView.heightAnchor.constraint(equalToConstant: 36)
    let transTop = translationLabel.topAnchor.constraint(
      equalTo: glyphView.bottomAnchor,
      constant: Self.translationSpacing
    )
    containerLeading = leading
    containerTrailing = trailing
    glyphHeightConstraint = glyphHeight
    translationTopConstraint = transTop

    NSLayoutConstraint.activate([
      leading,
      trailing,
      contentContainer.centerYAnchor.constraint(equalTo: centerYAnchor),

      glyphView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
      glyphView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
      glyphView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
      glyphHeight,

      transTop,
      translationLabel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
      translationLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
      translationLabel.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
    ])
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    glyphView.reset()
    translationLabel.stringValue = ""
    contentContainer.layer?.removeAllAnimations()
    contentContainer.layer?.transform = CATransform3DIdentity
  }

  func configure(
    line: LyricsLine,
    isActive: Bool,
    isDark: Bool,
    syllables: [LyricsSyllableTiming],
    time: TimeInterval,
    inset: CGFloat,
    contentWidth: CGFloat,
    animated: Bool = false
  ) {
    containerLeading?.constant = inset
    containerTrailing?.constant = -inset

    let wasActive = isActiveLine
    isActiveLine = isActive
    let fontSize = isActive ? Self.activeFontSize : Self.inactiveFontSize
    let weight: NSFont.Weight = isActive ? .bold : .semibold
    let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
    let paragraph = LyricsPresentation.paragraphStyle(lineSpacing: 6)

    let text = line.value.isEmpty ? " " : line.value
    let width = max(80, contentWidth)
    let layout = LyricsTextLayout(
      text: NSAttributedString(
        string: text,
        attributes: [
          .font: font,
          .foregroundColor: NSColor.white,
          .paragraphStyle: paragraph,
        ]
      ),
      width: width,
      maximumNumberOfLines: 6,
      lineBreakMode: .byWordWrapping
    )
    let imageHeight = max(ceil(layout.height), ceil(fontSize * 1.3))
    glyphHeightConstraint?.constant = imageHeight
    let scale = window?.backingScaleFactor ?? 2
    let size = CGSize(width: width, height: imageHeight)

    let resolvedDark = isDark || forcesDarkRaster
    // Catalyst `LyricTableCell.updateBlurredImageIfNeeded`: inactive lines get a soft
    // Core Image Gaussian blur while the active line stays razor sharp.
    let blurRadius = isActive ? 0 : 1.6 * scale
    let dimColor = isActive
      ? Self.activeDimColor(isDark: resolvedDark)
      : Self.inactiveColor(isDark: resolvedDark)
    glyphView.display(text: text, layout: layout, size: size, font: font, scale: scale,
                      dark: resolvedDark, syllables: isActive ? syllables : [],
                      unsung: dimColor, sung: Self.activeBrightColor(isDark: resolvedDark)) { color in
      Self.raster(text: text, width: width, layout: layout, size: size, scale: scale,
                  color: color, blurRadius: blurRadius, isDark: resolvedDark)
    }
    if isActive { updateFill(syllables: syllables, time: time) }

    let translationText = line.translation?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if translationText.isEmpty {
      translationLabel.stringValue = ""
      translationLabel.isHidden = true
      translationTopConstraint?.constant = 0
    } else {
      translationLabel.isHidden = false
      translationTopConstraint?.constant = Self.translationSpacing
      let translationParagraph = LyricsPresentation.paragraphStyle(lineSpacing: 3)
      translationLabel.attributedStringValue = NSAttributedString(
        string: translationText,
        attributes: [
          .font: NSFont.systemFont(ofSize: Self.translationFontSize, weight: .regular),
          .foregroundColor: isActive
            ? Self.activeTranslationColor(isDark: resolvedDark)
            : Self.inactiveColor(isDark: resolvedDark),
          .paragraphStyle: translationParagraph,
        ]
      )
    }

    let targetScale: CGFloat = isActive ? 1.0 : 0.97
    let targetTransform = CATransform3DMakeScale(targetScale, targetScale, 1)
    if animated, wasActive != isActive,
       !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let spring = CASpringAnimation(keyPath: "transform.scale")
      spring.fromValue = isActive ? 0.97 : 1.0
      spring.toValue = targetScale
      spring.mass = 1
      spring.stiffness = 220
      spring.damping = 20
      spring.initialVelocity = 0.2
      spring.duration = spring.settlingDuration
      contentContainer.layer?.add(spring, forKey: "lineScale")
      contentContainer.layer?.transform = targetTransform

      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = isActive ? 0.65 : 1.0
      fade.toValue = 1.0
      fade.duration = 0.18
      fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
      contentContainer.layer?.add(fade, forKey: "lineFade")
    } else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      contentContainer.layer?.transform = targetTransform
      CATransaction.commit()
    }
  }

  func updateFill(syllables: [LyricsSyllableTiming], time: TimeInterval) {
    guard isActiveLine else { return }
    glyphView.apply(syllables.map { $0.progress(at: time) })
  }

  private static func raster(
    text: String,
    width: CGFloat,
    layout: LyricsTextLayout,
    size: CGSize,
    origin: CGPoint = .zero,
    scale: CGFloat,
    color: NSColor,
    blurRadius: CGFloat,
    isDark: Bool
  )
    -> CGImage? {
    let key = "v3|\(isDark)|\(width)|\(size.width)x\(size.height)|\(scale)|\(blurRadius)|\(color.description)|\(text)" as NSString
    if let cached = rasterCache.object(forKey: key),
       let cgImage = cached.cgImage(forProposedRect: nil, context: nil, hints: nil) {
      return cgImage
    }
    guard let sharp = LyricsRasterizer.image(
      layout: layout,
      size: size,
      scale: scale,
      origin: origin,
      foregroundColor: color
    )
    else { return nil }
    let result: CGImage?
    if blurRadius > 0 {
      result = blurred(sharp, radius: blurRadius)
    } else {
      result = sharp
    }
    if let result {
      let pixelCost = Int(size.width * size.height * scale * scale * 4)
      rasterCache.setObject(
        NSImage(cgImage: result, size: size),
        forKey: key,
        cost: pixelCost
      )
    }
    return result
  }

  private static func blurred(_ image: CGImage, radius: CGFloat) -> CGImage? {
    let input = CIImage(cgImage: image)
    let output = input
      .clampedToExtent()
      .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
      .cropped(to: input.extent)
    return blurContext.createCGImage(output, from: input.extent)
  }
}

// MARK: - LyricsPaneBackgroundView

/// Opaque inspector surface following the window appearance: warm grey in light mode,
/// graphite in dark mode (matches the left sidebar surface).
@MainActor
final class LyricsPaneBackgroundView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.contentsGravity = .resize
    refresh()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(refresh),
      name: .macAppearanceChanged,
      object: nil
    )
  }

  required init?(coder: NSCoder) {
    nil
  }

  deinit { NotificationCenter.default.removeObserver(self) }

  static var paneColor: NSColor {
    NSColor(name: nil) { appearance in
      var resolved = MacTheme.sidebarBackgroundColor
      appearance.performAsCurrentDrawingAppearance {
        resolved = MacTheme.sidebarBackgroundColor.usingColorSpace(.sRGB)
          ?? MacTheme.sidebarBackgroundColor
      }
      return resolved
    }
  }

  @objc private func refresh() {
    let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
    var resolved = Self.paneColor.cgColor
    appearance.performAsCurrentDrawingAppearance {
      resolved = Self.paneColor.cgColor
    }
    layer?.backgroundColor = resolved
    needsDisplay = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    refresh()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    refresh()
  }

  override func draw(_ dirtyRect: NSRect) {
    Self.paneColor.setFill()
    dirtyRect.fill()
  }
}
