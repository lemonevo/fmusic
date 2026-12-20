//
//  LoginFormLayout.swift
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

extension LoginViewController {
  // MARK: - Layout

  func buildHeader() {
    iconView.image = NSApp.applicationIconImage
    iconView.imageScaling = .scaleProportionallyUpOrDown
    iconView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: 44),
      iconView.heightAnchor.constraint(equalToConstant: 44),
    ])

    titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
    titleLabel.textColor = .labelColor
    titleLabel.alignment = .center

    subtitleLabel.font = MacTheme.bodyFont
    subtitleLabel.textColor = .secondaryLabelColor
    subtitleLabel.alignment = .center
    subtitleLabel.lineBreakMode = .byWordWrapping
    subtitleLabel.maximumNumberOfLines = 2
    subtitleLabel.preferredMaxLayoutWidth = 340

    let header = NSStackView(views: [iconView, titleLabel, subtitleLabel])
    header.orientation = .vertical
    header.alignment = .centerX
    header.spacing = 4
    header.setCustomSpacing(10, after: iconView)
    header.translatesAutoresizingMaskIntoConstraints = false
    headerStack = header
    view.addSubview(header)

    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: view.topAnchor, constant: 26),
      header.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      header.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
      header.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
    ])
  }

  func buildFormCard() {
    cardView.translatesAutoresizingMaskIntoConstraints = false

    sourcePopup.removeAllItems()
    sourcePopup.addItems(withTitles: sourceTypes.map(\.selectorDescription))
    sourcePopup.font = MacTheme.bodyFont
    sourcePopup.selectItem(at: 0)
    sourcePopup.target = self
    sourcePopup.action = #selector(sourceTypeChanged)

    configureInputField(
      serverUrlField,
      placeholder: "https://dav.example.com/music",
      contentType: .URL
    )
    configureInputField(
      usernameField,
      placeholder: L10n.tr("Username"),
      contentType: .username
    )
    configureInputField(
      passwordField,
      placeholder: L10n.tr("Password"),
      contentType: .password
    )

    folderPathLabel.font = MacTheme.bodyFont
    folderPathLabel.textColor = .secondaryLabelColor
    folderPathLabel.lineBreakMode = .byTruncatingMiddle
    folderPathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    folderPathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    chooseFolderButton.title = L10n.tr("Choose Folder…")
    chooseFolderButton.bezelStyle = .rounded
    chooseFolderButton.target = self
    chooseFolderButton.action = #selector(chooseFolderPressed)
    chooseFolderButton.setContentHuggingPriority(.required, for: .horizontal)
    chooseFolderButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    let folderStack = NSStackView(views: [folderPathLabel, chooseFolderButton])
    folderStack.orientation = .horizontal
    folderStack.alignment = .centerY
    folderStack.spacing = 8

    sourceRow = makeRow(title: L10n.tr("Source"), control: sourcePopup)
    serverUrlRow = makeRow(title: L10n.tr("URL"), control: serverUrlField)
    usernameRow = makeRow(title: L10n.tr("Username"), control: usernameField)
    passwordRow = makeRow(title: L10n.tr("Password"), control: passwordField)
    folderRow = makeRow(title: L10n.tr("Local Folder"), control: folderStack)

    let rows: [NSStackView] = [sourceRow, serverUrlRow, usernameRow, passwordRow, folderRow]
    let cardStack = NSStackView(views: rows)
    cardStack.orientation = .vertical
    cardStack.alignment = .leading
    cardStack.spacing = 12
    // The local-folder form hides the URL/credentials rows; detaching hidden views lets the
    // card shrink to the remaining rows.
    cardStack.detachesHiddenViews = true
    cardStack.translatesAutoresizingMaskIntoConstraints = false
    for row in rows {
      row.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
    }

    cardView.addSubview(cardStack)
    view.addSubview(cardView)

    NSLayoutConstraint.activate([
      cardStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 16),
      cardStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 16),
      cardStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -16),
      cardStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -16),

      cardView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 20),
      cardView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
      cardView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
    ])
  }

  func buildBusyCard() {
    busyView.translatesAutoresizingMaskIntoConstraints = false
    busyView.isHidden = true

    busyTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
    busyTitleLabel.textColor = .labelColor
    busyTitleLabel.lineBreakMode = .byTruncatingTail

    busyStatusLabel.font = MacTheme.bodyFont
    busyStatusLabel.textColor = .labelColor
    busyStatusLabel.lineBreakMode = .byTruncatingTail

    busyDetailLabel.font = MacTheme.secondaryFont
    busyDetailLabel.textColor = .secondaryLabelColor
    busyDetailLabel.lineBreakMode = .byTruncatingTail

    progressIndicator.style = .bar
    progressIndicator.isIndeterminate = true
    progressIndicator.minValue = 0
    progressIndicator.maxValue = 1
    progressIndicator.doubleValue = 0

    for subview in [busyTitleLabel, busyStatusLabel, progressIndicator, busyDetailLabel] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      busyView.addSubview(subview)
    }
    view.addSubview(busyView)

    NSLayoutConstraint.activate([
      busyTitleLabel.topAnchor.constraint(equalTo: busyView.topAnchor, constant: 18),
      busyTitleLabel.leadingAnchor.constraint(equalTo: busyView.leadingAnchor, constant: 18),
      busyTitleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: busyView.trailingAnchor,
        constant: -18
      ),

      busyStatusLabel.topAnchor.constraint(equalTo: busyTitleLabel.bottomAnchor, constant: 10),
      busyStatusLabel.leadingAnchor.constraint(equalTo: busyTitleLabel.leadingAnchor),
      busyStatusLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: busyView.trailingAnchor,
        constant: -18
      ),

      progressIndicator.topAnchor.constraint(equalTo: busyStatusLabel.bottomAnchor, constant: 10),
      progressIndicator.leadingAnchor.constraint(equalTo: busyView.leadingAnchor, constant: 18),
      progressIndicator.trailingAnchor.constraint(equalTo: busyView.trailingAnchor, constant: -18),
      progressIndicator.heightAnchor.constraint(equalToConstant: 20),

      busyDetailLabel.topAnchor.constraint(
        equalTo: progressIndicator.bottomAnchor,
        constant: 6
      ),
      busyDetailLabel.leadingAnchor.constraint(equalTo: busyTitleLabel.leadingAnchor),
      busyDetailLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: busyView.trailingAnchor,
        constant: -18
      ),
      busyDetailLabel.bottomAnchor.constraint(equalTo: busyView.bottomAnchor, constant: -18),

      busyView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 20),
      busyView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      busyView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
    ])
  }

  func buildButtons() {
    cancelButton.title = L10n.tr("Cancel")
    cancelButton.bezelStyle = .rounded
    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.target = self
    cancelButton.action = #selector(cancelPressed)

    loginButton.title = L10n.tr("Login")
    loginButton.bezelStyle = .rounded
    loginButton.keyEquivalent = "\r"
    loginButton.target = self
    loginButton.action = #selector(submitPressed)

    let buttonRow = NSStackView(views: [cancelButton, loginButton])
    buttonRow.orientation = .horizontal
    buttonRow.alignment = .centerY
    buttonRow.spacing = 10
    buttonRow.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(buttonRow)

    NSLayoutConstraint.activate([
      buttonRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
      buttonRow.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
      buttonRow.topAnchor.constraint(greaterThanOrEqualTo: cardView.bottomAnchor, constant: 16),
      buttonRow.topAnchor.constraint(greaterThanOrEqualTo: busyView.bottomAnchor, constant: 16),
    ])
  }

  private func makeRow(title: String, control: NSView) -> NSStackView {
    let label = NSTextField(labelWithString: title)
    label.font = MacTheme.bodyFont
    label.textColor = .labelColor
    label.alignment = .right
    label.lineBreakMode = .byTruncatingTail
    label.setContentHuggingPriority(.required, for: .horizontal)
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    label.widthAnchor.constraint(equalToConstant: 92).isActive = true

    control.setContentHuggingPriority(.defaultLow, for: .horizontal)
    control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let row = NSStackView(views: [label, control])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
  }

  private func configureInputField(
    _ field: NSTextField,
    placeholder: String,
    contentType: NSTextContentType
  ) {
    field.font = MacTheme.bodyFont
    field.placeholderString = placeholder
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    field.contentType = contentType
    field.delegate = self
    // Return submits the form. The action is sent after the field editor committed its
    // text, so `stringValue` is guaranteed to contain the last typed character.
    field.target = self
    field.action = #selector(submitPressed)
  }
}

// MARK: - LoginCardView

/// Rounded card that hosts the form / progress content. Paints a dynamic background and a
/// hairline border like the settings cards, re-resolving the colours on appearance changes.
@MainActor
final class LoginCardView: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
  }

  required init?(coder: NSCoder) {
    nil
  }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
      layer?.borderColor = NSColor.separatorColor.cgColor
    }
    layer?.cornerRadius = 10
    layer?.borderWidth = 1
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
