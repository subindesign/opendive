import AppKit

/// A tiny background window the AX e2e drives: set the search field, press
/// Search, read the result label — without ever activating the app.
final class FixtureController: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var searchField: NSTextField!
    private var searchButton: NSButton!
    private var resultLabel: NSTextField!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 420, height: 150),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "FixtureApp"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 150))
        window.contentView = root

        let field = NSTextField()
        field.placeholderString = "Search field"
        field.stringValue = ""
        field.isEditable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 13)
        field.setAccessibilityLabel("Search field")
        field.setAccessibilityIdentifier("searchField")
        field.target = self
        field.action = #selector(runSearch(_:))

        let button = NSButton(title: "Search", target: self, action: #selector(runSearch(_:)))
        button.bezelStyle = .rounded
        button.setAccessibilityLabel("Search")
        button.setAccessibilityIdentifier("searchButton")

        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13)
        label.isEditable = false
        label.isSelectable = false
        label.setAccessibilityLabel("Results")
        label.setAccessibilityIdentifier("resultLabel")

        field.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(field)
        root.addSubview(button)
        root.addSubview(label)

        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            field.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),

            button.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            button.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 10),

            label.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            label.topAnchor.constraint(equalTo: button.bottomAnchor, constant: 10),
            label.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16),
        ])

        self.window = window
        self.searchField = field
        self.searchButton = button
        self.resultLabel = label

        // Show without activating the app: .accessory policy + orderFrontRegardless.
        window.orderFrontRegardless()
        NSAccessibility.post(element: window, notification: .layoutChanged)
    }

    @objc private func runSearch(_ sender: Any?) {
        let query = searchField.stringValue
        let result = "Results for: \(query)"
        let label = resultLabel!
        label.stringValue = result
        NSAccessibility.post(element: label, notification: .valueChanged)
    }
}

let app = NSApplication.shared
let controller = FixtureController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
