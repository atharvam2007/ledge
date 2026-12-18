import AppKit
import AVFoundation
import LedgeCore
import QuickLookThumbnailing

// MARK: - Notes

/// One plain-text scratch note, autosaved.
final class NotesView: NSView, NSTextViewDelegate {
    static let preferredHeight: CGFloat = 170

    private let scroll = NSScrollView()
    private let textView = NSTextView()
    private let placeholder = NSTextField(labelWithString: "Jot something down…")
    private var loaded = false

    var isEditing: Bool { window?.firstResponder === textView }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.07).cgColor

        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        addSubview(scroll)

        placeholder.font = .systemFont(ofSize: 13)
        placeholder.textColor = NSColor(white: 1, alpha: 0.3)
        addSubview(placeholder)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Loads the note the first time the tab is shown.
    func willShow() {
        guard !loaded else { return }
        loaded = true
        textView.string = NoteStore.shared.text
        placeholder.isHidden = !textView.string.isEmpty
    }

    func focus() {
        window?.makeKey()
        window?.makeFirstResponder(textView)
    }

    func didHide() {
        guard loaded else { return }
        NoteStore.shared.save(textView.string, immediately: true)
        if isEditing { window?.makeFirstResponder(nil) }
    }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !textView.string.isEmpty
        NoteStore.shared.save(textView.string)
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        textView.frame.size.width = scroll.contentSize.width
        placeholder.frame = CGRect(x: 13, y: bounds.height - 10 - 17, width: bounds.width - 26, height: 17)
    }

    override func mouseDown(with event: NSEvent) { focus() }
}

// MARK: - Tray

/// Files dropped on the notch, as a horizontal row of tiles you can drag back out.
final class TrayView: NSView {
    static let preferredHeight: CGFloat = 22 + 6 + TrayTile.size.height

    var onOpen: ((URL) -> Void)?
    var onRemove: ((URL) -> Void)?
    var onClear: (() -> Void)?
    /// A drag out of the tray finished (the pointer may now be away from the island).
    var onDragEnded: (() -> Void)?

    private let title = NSTextField(labelWithString: "")
    private let clearButton = NSButton()
    private let scroll = NSScrollView()
    private let row = FlippedRow()
    private let empty = NSView()
    private let emptyLabel = NSTextField(labelWithString: "Drop files on the notch to keep them here")
    private var tiles: [TrayTile] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = NSColor(white: 1, alpha: 0.6)

        clearButton.isBordered = false
        clearButton.attributedTitle = NSAttributedString(string: "Clear", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.systemBlue,
        ])
        clearButton.target = self
        clearButton.action = #selector(clearTapped)

        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = row

        emptyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        emptyLabel.textColor = NSColor(white: 1, alpha: 0.4)
        emptyLabel.alignment = .center
        empty.wantsLayer = true
        empty.layer?.cornerRadius = 12
        empty.layer?.borderWidth = 1
        empty.addSubview(emptyLabel)
        setDropTarget(false)

        for v in [title, clearButton, scroll, empty] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ items: [URL]) {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = items.reversed().map { url in
            let tile = TrayTile(url: url)
            tile.onOpen = { [weak self] in self?.onOpen?(url) }
            tile.onRemove = { [weak self] in self?.onRemove?(url) }
            tile.onDragEnded = { [weak self] in self?.onDragEnded?() }
            row.addSubview(tile)
            return tile
        }
        title.stringValue = items.isEmpty ? "Tray" : "Tray · \(items.count) \(items.count == 1 ? "file" : "files")"
        clearButton.isHidden = items.isEmpty
        empty.isHidden = !items.isEmpty
        scroll.isHidden = items.isEmpty
        needsLayout = true
    }

    /// Highlight while files are dragged over the island.
    func setDropTarget(_ on: Bool) {
        empty.layer?.borderColor = NSColor(white: 1, alpha: on ? 0.6 : 0.2).cgColor
        empty.layer?.backgroundColor = NSColor(white: 1, alpha: on ? 0.08 : 0).cgColor
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        title.frame = CGRect(x: 2, y: h - 18, width: 200, height: 16)
        clearButton.frame = CGRect(x: w - 44, y: h - 20, width: 44, height: 18)
        let body = CGRect(x: 0, y: 0, width: w, height: h - 28)
        scroll.frame = body
        let s = TrayTile.size
        for (i, t) in tiles.enumerated() {
            t.frame = CGRect(x: CGFloat(i) * (s.width + 6), y: 0, width: s.width, height: s.height)
        }
        row.frame = CGRect(x: 0, y: 0, width: max(CGFloat(tiles.count) * (s.width + 6) - 6, body.width), height: s.height)
        empty.frame = body
        emptyLabel.frame = CGRect(x: 8, y: (body.height - 16) / 2, width: body.width - 16, height: 16)
    }

    @objc private func clearTapped() { onClear?() }
}

private final class FlippedRow: NSView {
    override var isFlipped: Bool { true }
}

final class TrayTile: NSView, NSDraggingSource {
    static let size = CGSize(width: 70, height: 78)

    let url: URL
    var onOpen: (() -> Void)?
    var onRemove: (() -> Void)?
    var onDragEnded: (() -> Void)?

    private let icon = NSImageView()
    private let name = NSTextField(wrappingLabelWithString: "")
    private let close = NSButton()
    private var downPoint: NSPoint?
    private var hoverArea: NSTrackingArea?

    init(url: URL) {
        self.url = url
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        toolTip = url.path

        icon.image = NSWorkspace.shared.icon(forFile: url.path)
        icon.imageScaling = .scaleProportionallyUpOrDown
        name.stringValue = url.lastPathComponent
        name.font = .systemFont(ofSize: 10, weight: .medium)
        name.textColor = .white
        name.alignment = .center
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byTruncatingMiddle
        name.cell?.truncatesLastVisibleLine = true

        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        close.contentTintColor = NSColor(white: 1, alpha: 0.75)
        close.target = self
        close.action = #selector(removeTapped)
        close.isHidden = true

        for v in [icon, name, close] { addSubview(v) }
        loadThumbnail()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func loadThumbnail() {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 40, height: 40), scale: scale,
                                               representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self] rep, _ in
            guard let rep else { return }
            let image = rep.nsImage
            DispatchQueue.main.async { self?.icon.image = image }
        }
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: (bounds.width - 40) / 2, y: bounds.height - 6 - 40, width: 40, height: 40)
        name.frame = CGRect(x: 3, y: 2, width: bounds.width - 6, height: 28)
        close.frame = CGRect(x: bounds.width - 18, y: bounds.height - 18, width: 16, height: 16)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        hoverArea = t
    }

    override func mouseEntered(with event: NSEvent) {
        close.isHidden = false
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        close.isHidden = true
        layer?.backgroundColor = nil
    }

    override func mouseDown(with event: NSEvent) { downPoint = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let start = downPoint, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        downPoint = nil
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(icon.frame, contents: icon.image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if downPoint != nil, event.clickCount >= 1 { onOpen?() }
        downPoint = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .move, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // A drag to another folder on the same disk moves the file; the tray forgets it.
        TrayStore.shared.prune()
        onDragEnded?()
    }

    @objc private func removeTapped() { onRemove?() }
}

// MARK: - Mirror

/// Front camera preview. The camera runs only while this tab is on screen.
final class MirrorView: NSView {
    static let preferredHeight: CGFloat = 210

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "local.ledge.mirror")
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var wantRunning = false
    private let message = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        message.font = .systemFont(ofSize: 12, weight: .medium)
        message.textColor = NSColor(white: 1, alpha: 0.5)
        message.alignment = .center
        message.isHidden = true
        addSubview(message)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setOnScreen(_ on: Bool) {
        guard on != wantRunning else { return }
        wantRunning = on
        if on { start() } else { queue.async { [session] in if session.isRunning { session.stopRunning() } } }
    }

    private func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureIfNeeded()
            queue.async { [weak self] in
                guard let self, self.wantRunning, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if granted, self.wantRunning { self.start() } else if !granted { self.showMessage("Camera access is off for Ledge") }
                }
            }
        default:
            showMessage("Turn on camera access for Ledge in System Settings → Privacy & Security → Camera")
        }
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else {
            showMessage("No camera found")
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .medium
        if session.canAddInput(input) { session.addInput(input) }
        session.commitConfiguration()

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        if let c = layer.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        self.layer?.addSublayer(layer)
        preview = layer
        message.isHidden = true
        needsLayout = true
    }

    private func showMessage(_ text: String) {
        message.stringValue = text
        message.isHidden = false
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview?.frame = bounds
        CATransaction.commit()
        message.frame = CGRect(x: 12, y: bounds.midY - 9, width: bounds.width - 24, height: 18)
    }
}

// MARK: - Clipboard

/// Recent copied text; click a row to copy it again.
final class ClipboardView: NSView {
    static let preferredHeight: CGFloat = 22 + 6 + 5 * ClipRow.height

    var onCopy: ((ClipItem) -> Void)?
    var onRemove: ((ClipItem) -> Void)?
    var onClear: (() -> Void)?

    private let title = NSTextField(labelWithString: "Clipboard")
    private let clearButton = NSButton()
    private let scroll = NSScrollView()
    private let list = FlippedRow()
    private let empty = NSTextField(labelWithString: "Text you copy shows up here")
    private var rows: [ClipRow] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = NSColor(white: 1, alpha: 0.6)
        clearButton.isBordered = false
        clearButton.attributedTitle = NSAttributedString(string: "Clear", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.systemBlue,
        ])
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = list
        empty.font = .systemFont(ofSize: 12, weight: .medium)
        empty.textColor = NSColor(white: 1, alpha: 0.4)
        empty.alignment = .center
        for v in [title, clearButton, scroll, empty] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ items: [ClipItem]) {
        rows.forEach { $0.removeFromSuperview() }
        rows = items.map { item in
            let r = ClipRow(item: item)
            r.onCopy = { [weak self] in self?.onCopy?(item) }
            r.onRemove = { [weak self] in self?.onRemove?(item) }
            list.addSubview(r)
            return r
        }
        clearButton.isHidden = items.isEmpty
        empty.isHidden = !items.isEmpty
        needsLayout = true
    }

    /// Relative times ("2m") are refreshed when the tab opens.
    func refreshTimes() { rows.forEach { $0.updateTime() } }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        title.frame = CGRect(x: 2, y: h - 18, width: 200, height: 16)
        clearButton.frame = CGRect(x: w - 44, y: h - 20, width: 44, height: 18)
        let body = CGRect(x: 0, y: 0, width: w, height: h - 28)
        scroll.frame = body
        list.frame = CGRect(x: 0, y: 0, width: body.width, height: max(CGFloat(rows.count) * ClipRow.height, body.height))
        for (i, r) in rows.enumerated() {
            r.frame = CGRect(x: 0, y: CGFloat(i) * ClipRow.height, width: body.width, height: ClipRow.height)
        }
        empty.frame = CGRect(x: 0, y: body.midY - 8, width: w, height: 16)
    }

    @objc private func clearTapped() { onClear?() }
}

final class ClipRow: NSView {
    static let height: CGFloat = 30
    let item: ClipItem
    var onCopy: (() -> Void)?
    var onRemove: (() -> Void)?
    private let text = NSTextField(labelWithString: "")
    private let meta = NSTextField(labelWithString: "")
    private let close = NSButton()
    private var hoverArea: NSTrackingArea?

    init(item: ClipItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let oneLine = item.text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ⏎ ")
        text.stringValue = oneLine
        text.font = .systemFont(ofSize: 12, weight: .medium)
        text.textColor = .white
        text.lineBreakMode = .byTruncatingTail
        meta.font = .systemFont(ofSize: 11)
        meta.textColor = NSColor(white: 1, alpha: 0.4)
        meta.alignment = .right
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        close.contentTintColor = NSColor(white: 1, alpha: 0.6)
        close.target = self
        close.action = #selector(removeTapped)
        close.isHidden = true
        toolTip = String(item.text.prefix(500))
        for v in [text, meta, close] { addSubview(v) }
        updateTime()
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateTime() {
        let s = -item.date.timeIntervalSinceNow
        let ago = s < 60 ? "now" : s < 3600 ? "\(Int(s / 60))m" : s < 86400 ? "\(Int(s / 3600))h" : "\(Int(s / 86400))d"
        meta.stringValue = [item.app, ago].compactMap { $0 }.joined(separator: " · ")
    }

    override func layout() {
        super.layout()
        let h = bounds.height, w = bounds.width
        close.frame = CGRect(x: w - 22, y: (h - 16) / 2, width: 16, height: 16)
        let metaW = min((meta.stringValue as NSString).size(withAttributes: [.font: meta.font!]).width + 6, 140)
        meta.frame = CGRect(x: w - 26 - metaW, y: (h - 15) / 2, width: metaW, height: 15)
        text.frame = CGRect(x: 8, y: (h - 16) / 2, width: meta.frame.minX - 16, height: 16)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        hoverArea = t
    }

    override func mouseEntered(with event: NSEvent) {
        close.isHidden = false
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        close.isHidden = true
        layer?.backgroundColor = nil
    }

    override func mouseUp(with event: NSEvent) {
        onCopy?()
        layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.35).cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.layer?.backgroundColor = NSColor(white: 1, alpha: 0.1).cgColor
        }
    }

    @objc private func removeTapped() { onRemove?() }
}
