import AppKit
import LedgeCore

/// Ledge's Settings window. Plain AppKit, built only when first opened and
/// released when closed, so it costs nothing the rest of the time.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let google: GoogleCalendarSource
    private let useMacCalendar: () -> Bool
    private let setUseMacCalendar: (Bool) -> Void
    private let isLoginItemEnabled: () -> Bool
    private let toggleLoginItem: () -> Void
    var onClose: (() -> Void)?

    private let stack = NSStackView()
    private var clientIDField: NSTextField?
    private var clientSecretField: NSTextField?
    private var editingClient = false

    init(google: GoogleCalendarSource, useMacCalendar: @escaping () -> Bool,
         setUseMacCalendar: @escaping (Bool) -> Void,
         isLoginItemEnabled: @escaping () -> Bool, toggleLoginItem: @escaping () -> Void) {
        self.google = google
        self.useMacCalendar = useMacCalendar
        self.setUseMacCalendar = setUseMacCalendar
        self.isLoginItemEnabled = isLoginItemEnabled
        self.toggleLoginItem = toggleLoginItem

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Ledge Settings"
        window.minSize = NSSize(width: 440, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = doc
        window.contentView = scroll
        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])

        google.onAccountsChange = { [weak self] in self?.rebuild() }
        rebuild()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        google.reloadCalendarLists()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        google.onAccountsChange = nil
        if google.isSigningIn { google.cancelSignIn() }
        onClose?()
    }

    // MARK: Content

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        clientIDField = nil
        clientSecretField = nil

        add(header("Google Calendar"))
        add(note("Ledge reads the same Google calendars Notion Calendar shows, read-only, straight from Google. Choose which ones appear in the notch."))

        let auth = google.auth
        if !auth.isConfigured || editingClient {
            clientSection()
        } else {
            for account in google.accounts { accountSection(account) }
            let row = NSStackView()
            row.spacing = 8
            if google.isSigningIn {
                row.addArrangedSubview(button("Cancel", #selector(cancelSignIn)))
                row.addArrangedSubview(note("Finish signing in in your browser…"))
            } else {
                row.addArrangedSubview(button(google.accounts.isEmpty ? "Sign in with Google…" : "Add Another Google Account…",
                                              #selector(addAccount)))
            }
            add(spacer(4))
            add(row)
            if let err = google.lastError { add(note(err, color: .systemRed)) }
            if let sync = google.lastSync {
                let f = DateFormatter()
                f.timeStyle = .short
                add(note("Last updated \(f.string(from: sync))."))
            }
            if !auth.hasBuiltInClient { add(link("Change Google client…", #selector(editClient))) }
        }

        add(spacer(4))
        let leadRow = NSStackView()
        leadRow.spacing = 8
        leadRow.addArrangedSubview(NSTextField(labelWithString: "Show the next event in the notch:"))
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let current = UserDefaults.standard.integer(forKey: "NextUpLeadMinutes")
        for (title, minutes) in Self.leadChoices {
            popup.addItem(withTitle: title)
            popup.lastItem?.tag = minutes
        }
        popup.selectItem(withTag: current > 0 ? current : 10)
        popup.target = self
        popup.action = #selector(leadChanged(_:))
        leadRow.addArrangedSubview(popup)
        add(leadRow)
        add(note("The expanded notch always shows your next event; this sets when it also appears in the collapsed notch."))

        add(separator())
        add(header("Other calendars"))
        add(checkbox("Also show events from macOS Calendar (Internet Accounts)", on: useMacCalendar(), #selector(toggleMacCalendar(_:))))

        add(separator())
        add(header("System activities"))
        for (title, key, def_) in Self.systemToggles {
            let on = UserDefaults.standard.object(forKey: key) == nil ? def_ : UserDefaults.standard.bool(forKey: key)
            let box = checkbox(title, on: on, #selector(systemToggled(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(key)
            add(box)
        }

        add(separator())
        add(header("General"))
        add(checkbox("Open Ledge at login", on: isLoginItemEnabled(), #selector(toggleLogin(_:))))
    }

    private func clientSection() {
        add(note("One-time setup: Google needs an OAuth client for Ledge. In Google Cloud Console, create a project, enable the Google Calendar API, set up the OAuth consent screen (External, Testing) with your Google addresses as test users, then create an OAuth client ID of type “Desktop app”. Paste its ID and secret here."))
        add(link("Open Google Cloud Console", #selector(openConsole)))
        let id = NSTextField(string: google.auth.clientID)
        id.placeholderString = "Client ID (…apps.googleusercontent.com)"
        let secret = NSSecureTextField(string: google.auth.clientSecret)
        secret.placeholderString = "Client secret"
        for f in [id, secret] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 420).isActive = true
            add(f)
        }
        clientIDField = id
        clientSecretField = secret
        let row = NSStackView()
        row.spacing = 8
        row.addArrangedSubview(button("Save", #selector(saveClient)))
        if editingClient { row.addArrangedSubview(button("Cancel", #selector(cancelEditClient))) }
        add(row)
    }

    private func accountSection(_ account: GoogleAccount) {
        add(spacer(6))
        let row = NSStackView()
        row.spacing = 8
        let email = NSTextField(labelWithString: account.email)
        email.font = .systemFont(ofSize: 13, weight: .semibold)
        row.addArrangedSubview(email)
        if account.needsSignIn {
            row.addArrangedSubview(note("Signed out", color: .systemOrange))
            row.addArrangedSubview(button("Sign In Again…", #selector(addAccount)))
        }
        let remove = button("Remove", #selector(removeAccount(_:)))
        remove.identifier = NSUserInterfaceItemIdentifier(account.email)
        row.addArrangedSubview(remove)
        add(row)

        if account.calendars.isEmpty {
            add(note("Loading calendars…"))
        }
        for cal in account.calendars {
            let box = checkbox(cal.name, on: google.isSelected(account.email, cal), #selector(toggleCalendar(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(account.email + "\u{1}" + cal.id)
            let swatch = NSView()
            swatch.wantsLayer = true
            let c = GoogleCalendarSource.rgb(cal.colorHex)
            swatch.layer?.backgroundColor = NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: 1).cgColor
            swatch.layer?.cornerRadius = 3
            swatch.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([swatch.widthAnchor.constraint(equalToConstant: 10),
                                         swatch.heightAnchor.constraint(equalToConstant: 10)])
            let line = NSStackView(views: [spacer(10, horizontal: true), swatch, box])
            line.spacing = 6
            add(line)
        }
    }

    static let leadChoices: [(String, Int)] = [
        ("10 minutes before", 10), ("30 minutes before", 30), ("1 hour before", 60),
        ("3 hours before", 180), ("Always (next 24 hours)", 1440),
    ]
    var onLeadChange: ((Int) -> Void)?
    var onSystemToggle: ((String, Bool) -> Void)?

    static let systemToggles: [(String, String, Bool)] = [
        ("Bluetooth devices connecting, with battery levels", "SysDevices", true),
        ("Charging, low battery and Low Power Mode", "SysPower", true),
        ("Finished downloads (asks for access to Downloads)", "SysDownloads", false),
        ("Volume and brightness bar", "SysLevels", true),
        ("Replace the macOS volume/brightness pop-up (needs Accessibility)", "SysReplaceHUD", true),
        ("Microphone and camera in use", "SysPrivacy", true),
        ("Clipboard history (text only, skips password managers; off deletes it)", "SysClipboard", true),
        ("Claude Code alerts (adds hooks to ~/.claude/settings.json)", "ClaudeAlerts", false),
    ]

    @objc private func systemToggled(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        onSystemToggle?(key, sender.state == .on)
    }

    @objc private func leadChanged(_ sender: NSPopUpButton) {
        onLeadChange?(sender.selectedTag())
    }

    // MARK: Actions

    @objc private func addAccount() { google.addAccount() }
    @objc private func cancelSignIn() { google.cancelSignIn() }

    @objc private func removeAccount(_ sender: NSButton) {
        guard let email = sender.identifier?.rawValue else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(email)?"
        alert.informativeText = "Ledge will stop showing its calendars and sign it out. You can add it again any time."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.google.removeAccount(email) }
        }
    }

    @objc private func toggleCalendar(_ sender: NSButton) {
        guard let parts = sender.identifier?.rawValue.split(separator: "\u{1}", maxSplits: 1), parts.count == 2,
              let account = google.accounts.first(where: { $0.email == parts[0] }),
              let cal = account.calendars.first(where: { $0.id == parts[1] }) else { return }
        google.setSelected(sender.state == .on, account.email, cal)
    }

    @objc private func saveClient() {
        google.auth.clientID = clientIDField?.stringValue ?? ""
        google.auth.clientSecret = clientSecretField?.stringValue ?? ""
        editingClient = false
        rebuild()
    }

    @objc private func editClient() { editingClient = true; rebuild() }
    @objc private func cancelEditClient() { editingClient = false; rebuild() }

    @objc private func openConsole() {
        NSWorkspace.shared.open(URL(string: "https://console.cloud.google.com/apis/credentials")!)
    }

    @objc private func toggleMacCalendar(_ sender: NSButton) { setUseMacCalendar(sender.state == .on) }
    @objc private func toggleLogin(_ sender: NSButton) { toggleLoginItem(); rebuild() }

    // MARK: Building blocks

    private func add(_ v: NSView) { stack.addArrangedSubview(v) }

    private func header(_ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.font = .systemFont(ofSize: 15, weight: .bold)
        return t
    }

    private func note(_ s: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: s)
        t.textColor = color
        t.font = .systemFont(ofSize: 12)
        t.preferredMaxLayoutWidth = 440
        return t
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        return b
    }

    private func link(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.contentTintColor = .linkColor
        b.font = .systemFont(ofSize: 12)
        return b
    }

    private func checkbox(_ title: String, on: Bool, _ action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.state = on ? .on : .off
        return b
    }

    private func separator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: 452).isActive = true
        return box
    }

    private func spacer(_ size: CGFloat, horizontal: Bool = false) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        (horizontal ? v.widthAnchor : v.heightAnchor).constraint(equalToConstant: size).isActive = true
        return v
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
