//
//  MacAppIconOption.swift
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
import fmusicKit

enum MacAppIconOption: String, CaseIterable, Identifiable, Sendable {
  case waveform = "Waveform"
  case vinyl = "Vinyl"

  var id: String { rawValue }
  var localizedTitle: String { L10n.tr(rawValue) }

  func image() -> NSImage {
    NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      let transform = NSAffineTransform()
      transform.scaleX(by: rect.width / 100, yBy: rect.height / 100)
      transform.concat()
      func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
      }
      func disc(_ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(ovalIn: NSRect(x: 50 - radius, y: 50 - radius, width: 2 * radius, height: 2 * radius))
      }
      let tile = NSBezierPath(roundedRect: NSRect(x: 9, y: 9, width: 82, height: 82), xRadius: 19, yRadius: 19)
      let palette = self == .vinyl ? [0xffedc7, 0xff9966] : [0x394793, 0x10132e]
      NSGradient(colors: palette.map(color))?.draw(in: tile, angle: -65)
      if self == .vinyl {
        NSGradient(colors: [0x191825, 0x514958, 0x171522, 0x383544, 0x11101c].map(color))?
          .draw(in: disc(32), angle: 35)
        NSColor.white.withAlphaComponent(0.15).setStroke()
        for radius: CGFloat in [17, 20, 23, 26, 29] {
          let groove = disc(radius)
          groove.lineWidth = 0.55
          groove.stroke()
        }
        color(0xff604c).setFill()
        disc(12).fill()
        color(0xffedc7).setFill()
        disc(4).fill()
      } else {
        let heights: [CGFloat] = [13, 32, 53, 24, 41, 20, 10]
        for (i, height) in heights.enumerated() {
          let bar = NSRect(x: 20 + CGFloat(i) * 9, y: 50 - height / 2, width: 6, height: height)
          NSGradient(starting: color(0x56dffd), ending: color(0xb3ffde))?
            .draw(in: NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3), angle: 90)
        }
      }
      return true
    }
  }
}
