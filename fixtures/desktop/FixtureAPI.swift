import AppKit
import CryptoKit

// A cooperative API on the synthetic app's stdin/stdout only. No process lookup,
// system events, accessibility grants or inter-application control are involved.
private struct Control: Encodable {
  let id: String
  let role: String
  let text: String
}

private struct ViewState: Encodable {
  let target = "native:org.orbit.fixture"
  let source = "application"
  let generation = 1
  let width: Int
  let height: Int
  let elements: [Control]
  let fingerprint: String

  @MainActor init(_ app: OrbitFixture) throws {
    // Check only the fixture's own activation history. A test must also fail
    // if it briefly took focus and gave it back between commands.
    guard !app.becameActive, !app.becameKey, !NSApp.isActive, !app.window.isKeyWindow,
      let controls = app.linkedSearchControls,
      let output = controls.output.accessibilityValue() as? String,
      output == app.result.stringValue,
      let title = controls.submit.accessibilityTitle(), title == app.button.title,
      controls.field.accessibilityValue() as? String == app.search.stringValue
    else {
      throw CocoaError(.userCancelled)
    }
    width = Int(app.window.frame.width)
    height = Int(app.window.frame.height)
    elements = [
      Control(
        id: controls.field.accessibilityIdentifier(), role: "textbox",
        text: app.search.stringValue.isEmpty
          ? app.search.accessibilityLabel() ?? "Search" : app.search.stringValue),
      Control(id: controls.submit.accessibilityIdentifier(), role: "button", text: title),
      Control(
        id: controls.output.accessibilityIdentifier(), role: "text", text: output),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    fingerprint = SHA256.hash(data: try encoder.encode(elements))
      .map { String(format: "%02x", $0) }.joined()
  }
}

private struct Step: Decodable, Sendable {
  enum Operation: String, Decodable { case observe, type, click }
  let operation: Operation
  let id: String?
  let value: String?
  let fingerprint: String?
}

@MainActor extension OrbitFixture {
  private func handle(_ step: Step) throws -> ViewState {
    let before = try ViewState(self)
    guard step.operation != .observe else { return before }
    guard before.fingerprint == step.fingerprint else { throw CocoaError(.userCancelled) }
    switch step.operation {
    case .type:
      guard step.id == search.accessibilityIdentifier(), let value = step.value,
        value.utf8.count <= 120, search.isEditable
      else { throw CocoaError(.userCancelled) }
      search.stringValue = value
    case .click:
      guard step.id == button.accessibilityIdentifier(), button.isEnabled, step.value == nil
      else { throw CocoaError(.userCancelled) }
      button.performClick(nil)
    case .observe: break
    }
    return try ViewState(self)
  }

  func startFixtureAPI() {
    Task.detached {
      do {
        for _ in 0..<80 {
          guard let line = readLine() else { exit(0) }
          guard line.utf8.count <= 2048 else { exit(6) }
          let step = try JSONDecoder().decode(Step.self, from: Data(line.utf8))
          let reply = try await self.handle(step)
          let data = try JSONEncoder().encode(reply)
          try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
        }
      } catch { exit(7) }
      exit(8)
    }
  }
}
