import AppKit

@MainActor @main
final class OrbitFixture: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
  let window = NSWindow(
    contentRect: CGRect(x: 220, y: 200, width: 512, height: 328),
    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  let search = NSTextField()
  let result = NSTextField(labelWithString: "Ready")
  let button = NSButton()
  let secret = NSSecureTextField()
  let toggle = NSButton(checkboxWithTitle: "Flag result", target: nil, action: nil)
  private(set) var becameActive = false

  static func main() {
    let app = NSApplication.shared
    let delegate = OrbitFixture()
    app.delegate = delegate
    _ = app.setActivationPolicy(
      CommandLine.arguments.contains("--fixture-api") ? .accessory : .regular)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window.title = "Orbit Fixture"
    window.isReleasedWhenClosed = false
    let heading = NSTextField(labelWithString: "Synthetic search")
    heading.font = .systemFont(ofSize: 20, weight: .semibold)
    search.identifier = NSUserInterfaceItemIdentifier("fixture-search")
    search.setAccessibilityIdentifier("fixture-search")
    search.setAccessibilityLabel("Search")
    search.placeholderString = "Search"
    search.delegate = self
    search.target = self
    search.action = #selector(run)
    button.title = "Run search"
    button.bezelStyle = .rounded
    button.target = self
    button.action = #selector(run)
    button.setAccessibilityIdentifier("fixture-submit")
    result.setAccessibilityIdentifier("fixture-result")
    button.setAccessibilityLinkedUIElements([result])
    search.setAccessibilityLinkedUIElements([result])
    result.isSelectable = true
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
    let column = NSStackView(views: [heading, line, result, toggle, label, secret])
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
    if CommandLine.arguments.contains("--fixture-api") {
      window.orderFront(nil)
      startFixtureAPI()
      return
    }
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(search)
    if CommandLine.arguments.contains("--self-test") {
      guard search.accessibilityLabel() == "Search",
        button.accessibilityIdentifier() == "fixture-submit",
        result.stringValue == "Ready", search.isEditable, button.isEnabled
      else { exit(3) }
      search.stringValue = "Nebula"
      button.performClick(nil)
      guard result.stringValue == "Results for Nebula" else { exit(4) }
      toggle.performClick(nil)
      guard toggle.state == .on else { exit(5) }
      print("AppKit fixture passed in-process control and accessibility metadata checks.")
      exit(0)
    }
  }

  @objc func run() {
    result.stringValue =
      search.stringValue.isEmpty ? "Enter a search" : "Results for " + search.stringValue
  }

  func applicationDidBecomeActive(_ notification: Notification) { becameActive = true }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
