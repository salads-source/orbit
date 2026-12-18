import AppKit

@MainActor @main
final class OrbitFixture: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
  let window = NSWindow(
    contentRect: CGRect(x: 220, y: 200, width: 512, height: 328),
    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  let search = NSTextField()
  let result = NSTextField(labelWithString: "Ready")
  let receipt = NSTextField(labelWithString: "")
  let button = NSButton()
  let secret = NSSecureTextField()
  let toggle = NSButton(checkboxWithTitle: "Flag result", target: nil, action: nil)
  private(set) var becameActive = false
  private(set) var becameKey = false

  static func main() {
    let app = NSApplication.shared
    let delegate = OrbitFixture()
    app.delegate = delegate
    let testing =
      CommandLine.arguments.contains("--fixture-api")
      || CommandLine.arguments.contains("--self-test")
    _ = app.setActivationPolicy(testing ? .accessory : .regular)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window.title = "Orbit Fixture"
    window.delegate = self
    window.isReleasedWhenClosed = false
    let heading = NSTextField(labelWithString: "Synthetic search")
    heading.font = .systemFont(ofSize: 20, weight: .semibold)
    search.identifier = NSUserInterfaceItemIdentifier("fixture-search")
    search.setAccessibilityIdentifier("fixture-search")
    search.setAccessibilityLabel("Search")
    search.placeholderString = "Search"
    search.delegate = self
    search.target = self
    search.action = #selector(run(_:))
    button.title = "Run search"
    button.bezelStyle = .rounded
    button.target = self
    button.action = #selector(run(_:))
    button.setAccessibilityIdentifier("fixture-submit")
    result.setAccessibilityIdentifier("fixture-result")
    result.isSelectable = true
    receipt.setAccessibilityIdentifier("fixture-search-focus")
    receipt.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
    receipt.textColor = .secondaryLabelColor
    toggle.setAccessibilityIdentifier("fixture-flag")
    secret.stringValue = "dummy-fixture-only"
    secret.setAccessibilityIdentifier("fixture-secret")
    secret.setAccessibilityLabel("Password")
    let line = NSStackView(views: [search, button])
    line.orientation = .horizontal
    line.spacing = 10
    search.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let label = NSTextField(labelWithString: "Synthetic password field")
    label.textColor = .secondaryLabelColor
    let column = NSStackView(views: [heading, line, result, receipt, toggle, label, secret])
    column.orientation = .vertical
    column.spacing = 15
    column.alignment = .leading
    column.translatesAutoresizingMaskIntoConstraints = false
    guard let content = window.contentView else { exit(2) }
    content.addSubview(column)
    NSLayoutConstraint.activate([
      column.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
      column.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
      column.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
      line.widthAnchor.constraint(equalTo: column.widthAnchor),
      secret.widthAnchor.constraint(equalTo: column.widthAnchor),
    ])
    window.minSize = NSSize(width: 390, height: 340)
    // AppKit exposes the cells in this view hierarchy. Setting the links on
    // their enclosing views alone leaves the accessible button unconnected.
    guard let controls = searchControls else { exit(11) }
    for view: NSControl in [search, button, result, receipt, toggle, secret] {
      let cell = NSAccessibility.unignoredDescendant(of: view) as? NSCell
      cell?.setAccessibilityIdentifier(view.accessibilityIdentifier())
    }
    controls.field.setAccessibilityLabel("Search")
    controls.field.setAccessibilityLinkedUIElements([controls.output])
    controls.submit.setAccessibilityLinkedUIElements([controls.output])
    if CommandLine.arguments.contains("--fixture-api") {
      window.orderFront(nil)
      startFixtureAPI()
      return
    }
    if CommandLine.arguments.contains("--self-test") {
      window.orderFront(nil)
      guard let accessible = linkedSearchControls,
        accessible.field.accessibilityLabel() == "Search",
        accessible.output.accessibilityValue() as? String == "Ready",
        accessible.submit.accessibilityTitle() == "Run search",
        result.stringValue == "Ready", receipt.stringValue.isEmpty,
        search.isEditable, button.isEnabled
      else { exit(3) }
      accessible.submit.setAccessibilityLinkedUIElements([accessible.field])
      guard linkedSearchControls == nil else { exit(13) }
      accessible.submit.setAccessibilityLinkedUIElements([accessible.output])
      guard linkedSearchControls != nil else { exit(14) }
      search.stringValue = "Nebula"
      guard accessible.field.accessibilityValue() as? String == "Nebula",
        accessible.output.accessibilityValue() as? String == "Ready"
      else { exit(12) }
      // Never repeat a press based on the method's Boolean return value.
      // Observe the output reached through the actual control's link.
      _ = accessible.submit.accessibilityPerformPress()
      guard let updated = linkedSearchControls, updated.output === accessible.output,
        updated.output.accessibilityValue() as? String == "Results for Nebula",
        updated.submit.accessibilityTitle() == "Run search",
        result.stringValue == "Results for Nebula",
        receipt.stringValue == "Button · In background · No prior focus",
        !becameActive, !becameKey
      else { exit(4) }
      guard search.sendAction(search.action, to: self),
        receipt.stringValue == "Field · In background · No prior focus",
        Self.focus(active: true, key: false, prior: false) == "In front",
        Self.focus(active: true, key: true, prior: true) == "In front",
        Self.focus(active: false, key: true, prior: false) == "Focus uncertain",
        Self.focus(active: false, key: false, prior: true) == "In background · Had focus earlier"
      else { exit(9) }
      toggle.performClick(nil)
      guard toggle.state == .on else { exit(5) }
      print("AppKit fixture passed in-process control, focus and accessible result link checks.")
      exit(0)
    }
    // Respect a background launch. A key-window request would contaminate
    // the focus witness before the user even sends a command.
    if NSApp.isActive {
      window.makeKeyAndOrderFront(nil)
    } else {
      window.orderFront(nil)
    }
    window.makeFirstResponder(search)
  }

  struct SearchControls {
    let field: NSCell
    let submit: NSCell
    let output: NSCell
  }

  private var searchControls: SearchControls? {
    guard let field = NSAccessibility.unignoredDescendant(of: search) as? NSCell,
      let submit = NSAccessibility.unignoredDescendant(of: button) as? NSCell,
      let output = NSAccessibility.unignoredDescendant(of: result) as? NSCell,
      field.accessibilityRole() == .textField, submit.accessibilityRole() == .button,
      output.accessibilityRole() == .staticText
    else { return nil }
    return SearchControls(field: field, submit: submit, output: output)
  }

  var linkedSearchControls: SearchControls? {
    guard let controls = searchControls,
      controls.field.accessibilityIdentifier() == "fixture-search",
      controls.submit.accessibilityIdentifier() == "fixture-submit",
      controls.output.accessibilityIdentifier() == "fixture-result"
    else { return nil }
    for sender in [controls.field, controls.submit] {
      guard let links = sender.accessibilityLinkedUIElements(), links.count == 1,
        (links.first as? NSCell) === controls.output
      else { return nil }
    }
    return controls
  }

  // Freeze this process's own activation and key-window history at dispatch.
  // Never inspect another app, install an input monitor or infer the caller.
  private static func focus(active: Bool, key: Bool, prior: Bool) -> String {
    if active { return "In front" }
    if key { return "Focus uncertain" }
    return prior ? "In background · Had focus earlier" : "In background · No prior focus"
  }

  @objc func run(_ sender: NSControl) {
    let state = Self.focus(
      active: NSApp.isActive, key: window.isKeyWindow, prior: becameActive || becameKey)
    let source = sender === button ? "Button" : "Field"
    result.stringValue =
      search.stringValue.isEmpty ? "Enter a search" : "Results for " + search.stringValue
    receipt.stringValue = "\(source) · \(state)"
  }

  func applicationDidBecomeActive(_ notification: Notification) { becameActive = true }
  func windowDidBecomeKey(_ notification: Notification) { becameKey = true }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
