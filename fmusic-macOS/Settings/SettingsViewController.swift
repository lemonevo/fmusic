//
//  SettingsViewController.swift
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

/// Root of the settings window: 210 pt sidebar plus the selected form page.
@MainActor
final class SettingsViewController: NSViewController {
  static let contentSize = NSSize(width: 900, height: 620)
  static let sidebarWidth: CGFloat = 210

  private let sidebarViewController = SettingsSidebarViewController()
  private let contentBackground = SettingsBackgroundView()
  private let separatorView = SettingsBackgroundView()

  private var currentPage: SettingsPage?
  private var currentPageViewController: SettingsPageViewController?
  private let heading = NSTextField(labelWithString: "")
  private var sectionPicker: SettingsSegmentedControl?
  private var transitionToken = 0

  override func loadView() {
    let root = NSView(frame: NSRect(origin: .zero, size: Self.contentSize))
    root.wantsLayer = true

    contentBackground.backgroundColor = MacTheme.contentBackgroundColor
    contentBackground.translatesAutoresizingMaskIntoConstraints = false

    separatorView.backgroundColor = MacTheme.columnDividerColor
    separatorView.translatesAutoresizingMaskIntoConstraints = false
    separatorView.widthAnchor.constraint(equalToConstant: 1).isActive = true

    addChild(sidebarViewController)
    sidebarViewController.view.translatesAutoresizingMaskIntoConstraints = false

    root.addSubview(contentBackground)
    root.addSubview(sidebarViewController.view)
    root.addSubview(separatorView)
    heading.font = MacTheme.largeTitleFont
    heading.textColor = .labelColor
    heading.translatesAutoresizingMaskIntoConstraints = false
    contentBackground.addSubview(heading)

    let sidebarLeading = sidebarViewController.view.leadingAnchor.constraint(
      equalTo: root.leadingAnchor
    )
    let contentLeading = contentBackground.leadingAnchor.constraint(
      equalTo: separatorView.trailingAnchor
    )
    NSLayoutConstraint.activate([
      heading.leadingAnchor.constraint(equalTo: contentBackground.leadingAnchor, constant: 48),
      heading.centerYAnchor.constraint(equalTo: contentBackground.topAnchor, constant: 66),
      sidebarViewController.view.topAnchor.constraint(equalTo: root.topAnchor),
      sidebarLeading,
      sidebarViewController.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      sidebarViewController.view.widthAnchor.constraint(
        equalToConstant: Self.sidebarWidth
      ),

      separatorView.topAnchor.constraint(equalTo: root.topAnchor),
      separatorView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
      separatorView.leadingAnchor.constraint(
        equalTo: sidebarViewController.view.trailingAnchor
      ),

      contentBackground.topAnchor.constraint(equalTo: root.topAnchor),
      contentLeading,
      contentBackground.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      contentBackground.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ])
    self.view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    sidebarViewController.onSelectionChanged = { [weak self] page, title in
      self?.show(page: page, animated: true)
      if let title { self?.currentPageViewController?.reveal(title) }
    }
    sidebarViewController.select(page: .general)
    show(page: .general, animated: false)
  }

  func showLibrarySources() {
    _ = dismissSearch()
    sidebarViewController.select(page: .account)
    show(page: .account, animated: false)
  }

  func focusSearch() { sidebarViewController.focusSearch() }

  func dismissSearch() -> Bool { sidebarViewController.dismissSearch() }

  private func updateHeading(for page: SettingsPage) {
    heading.stringValue = page.categoryTitle
    let sections = page.sections
    if currentPage?.category == page.category {
      sectionPicker?.selectedSegment = sections.firstIndex(of: page) ?? 0
      return
    }
    sectionPicker?.removeFromSuperview()
    sectionPicker = nil
    guard sections.count > 1 else { return }
    let picker = SettingsSegmentedControl(
      labels: sections.map(\.title), selectedIndex: sections.firstIndex(of: page) ?? 0
    ) { [weak self] index in
      guard sections.indices.contains(index) else { return }
      self?.show(page: sections[index], animated: true)
    }
    picker.setAccessibilityLabel(page.categoryTitle)
    picker.translatesAutoresizingMaskIntoConstraints = false
    contentBackground.addSubview(picker)
    NSLayoutConstraint.activate([
      picker.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
      picker.trailingAnchor.constraint(equalTo: contentBackground.trailingAnchor, constant: -48),
      picker.leadingAnchor.constraint(greaterThanOrEqualTo: heading.trailingAnchor, constant: 12),
    ])
    sectionPicker = picker
  }

  // MARK: - Page switching

  private func show(page: SettingsPage, animated: Bool) {
    guard currentPage != page else { return }
    updateHeading(for: page)
    currentPage = page
    transitionToken += 1
    let token = transitionToken

    let outgoing = currentPageViewController
    let controller = page.makeViewController()
    addChild(controller)
    controller.view.wantsLayer = true
    controller.view.translatesAutoresizingMaskIntoConstraints = false
    contentBackground.addSubview(controller.view)
    NSLayoutConstraint.activate([
      controller.view.topAnchor.constraint(equalTo: contentBackground.topAnchor, constant: 88),
      controller.view.leadingAnchor.constraint(equalTo: contentBackground.leadingAnchor),
      controller.view.trailingAnchor.constraint(equalTo: contentBackground.trailingAnchor),
      controller.view.bottomAnchor.constraint(equalTo: contentBackground.bottomAnchor),
    ])
    currentPageViewController = controller

    let shouldAnimate = animated
      && outgoing != nil
      && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    guard shouldAnimate, let outgoing else {
      outgoing?.view.removeFromSuperview()
      outgoing?.removeFromParent()
      return
    }

    outgoing.view.wantsLayer = true
    controller.view.alphaValue = 0
    if let layer = controller.view.layer {
      let slide = CABasicAnimation(keyPath: "transform.translation.x")
      slide.fromValue = 8
      slide.toValue = 0
      slide.duration = 0.16
      slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(slide, forKey: "settingsPageSlide")
    }

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.16
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      controller.view.animator().alphaValue = 1
      outgoing.view.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      Task { @MainActor [weak self] in
        outgoing.view.removeFromSuperview()
        outgoing.removeFromParent()
        if self?.transitionToken == token {
          controller.view.alphaValue = 1
        }
      }
    })
  }
}
