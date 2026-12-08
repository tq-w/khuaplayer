import AppKit

final class SPPlaylistAnimation: NSAnimation {
    var onFrame: ((CGFloat, Bool) -> Void)?

    override var currentProgress: NSAnimation.Progress {
        get { super.currentProgress }
        set {
            super.currentProgress = newValue
            onFrame?(CGFloat(currentValue), newValue >= 1)
        }
    }
}

private final class SPPlaylistRowView: NSTableRowView {
    private var hovered = false

    override func prepareForReuse() {
        super.prepareForReuse()
        setHovered(false)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard hovered, !isSelected else { return }
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 7, yRadius: 7).fill()
    }

    func setHovered(_ value: Bool) {
        guard hovered != value else { return }
        hovered = value
        needsDisplay = true
    }
}

private final class SPPlaylistTableView: NSTableView {
    private var hoverArea: NSTrackingArea?
    private weak var hoveredRow: SPPlaylistRowView?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverArea == nil {
            let area = NSTrackingArea(rect: .zero, options: [
                .inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved
            ], owner: self)
            addTrackingArea(area)
            hoverArea = area
        }
        updateHoverUnderPointer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(updateHoverUnderPointer), name: name, object: window)
            }
        }
        updateHoverUnderPointer()
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === hoverArea { updateHover(at: event.locationInWindow) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: event.locationInWindow)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === hoverArea { setHoveredRow(nil) }
        else { super.mouseExited(with: event) }
    }

    @objc func updateHoverUnderPointer() {
        updateHover(at: window?.mouseLocationOutsideOfEventStream)
    }

    private func updateHover(at windowPoint: NSPoint?) {
        guard window?.isKeyWindow == true, let windowPoint else {
            setHoveredRow(nil)
            return
        }
        let point = convert(windowPoint, from: nil)
        let index = visibleRect.contains(point) ? row(at: point) : -1
        let rowView = index >= 0 ? rowView(atRow: index, makeIfNecessary: false) as? SPPlaylistRowView : nil
        setHoveredRow(rowView)
    }

    private func setHoveredRow(_ row: SPPlaylistRowView?) {
        if hoveredRow !== row {
            hoveredRow?.setHovered(false)
            hoveredRow = row
        }
        row?.setHovered(true)
    }
}

final class SPPlaylistPanel: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    var onPlay: ((URL) -> Void)?
    var onClose: (() -> Void)?
    var onViewChange: (() -> Void)?
    private(set) var showsThumbnails = false

    private let heading = NSTextField(labelWithString: L("playlist.title"))
    private let viewButton = NSButton()
    private let closeButton = NSButton()
    private let header = NSStackView()
    private let scrollView = NSScrollView()
    private let table = SPPlaylistTableView()
    private var urls: [URL] = []
    private var currentIndex = -1
    private var updatingSelection = false
    private var pickingFromList = false
    private var thumbnailRefreshQueued = false
    private var thumbnailRequests: [URL: SPTimelineThumbnailer] = [:]
    private let thumbnailCache = NSCache<NSURL, NSImage>()
    private let videoPlaceholder = NSImage(systemSymbolName: "film", accessibilityDescription: nil) ?? NSImage()
    private let audioPlaceholder = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) ?? NSImage()
    private static let audioExtensions = Set(SPDefaultPlayer.formats.filter { !$0.isVideo }.flatMap(\.exts))

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .sidebar
        blendingMode = .behindWindow
        state = .followsWindowActiveState

        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton.bezelStyle = .accessoryBarAction
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.imagePosition = .imageOnly
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setAccessibilityLabel(L("playlist.close"))
        closeButton.toolTip = L("playlist.close")
        closeButton.target = self
        closeButton.action = #selector(close)

        viewButton.bezelStyle = .accessoryBarAction
        viewButton.imagePosition = .imageOnly
        viewButton.setContentHuggingPriority(.required, for: .horizontal)
        viewButton.target = self
        viewButton.action = #selector(toggleView)
        updateViewButton()

        header.addArrangedSubview(heading)
        header.addArrangedSubview(viewButton)
        header.addArrangedSubview(closeButton)
        header.orientation = .horizontal
        header.distribution = .fill
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("playlist.file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .medium
        table.backgroundColor = .clear
        table.setAccessibilityLabel(L("playlist.title"))
        table.dataSource = self
        table.delegate = self

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.documentView = table
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(table, selector: #selector(SPPlaylistTableView.updateHoverUnderPointer),
                                               name: NSView.boundsDidChangeNotification, object: clipView)
        NotificationCenter.default.addObserver(self, selector: #selector(queueThumbnailRefresh),
                                               name: NSView.boundsDidChangeNotification, object: clipView)
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024
        thumbnailCache.countLimit = 128
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 38),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelThumbnailRequests() }
        else { queueThumbnailRefresh() }
    }

    @objc private func toggleView() {
        let clip = scrollView.contentView
        let oldOrigin = clip.bounds.origin
        let anchor = table.rows(in: table.visibleRect).location
        let rowFrame = anchor < table.numberOfRows ? table.rect(ofRow: anchor) : .zero
        let rowOffset = (oldOrigin.y - rowFrame.minY) / max(1, rowFrame.height)

        showsThumbnails.toggle()
        updateViewButton()
        if !showsThumbnails { cancelThumbnailRequests() }
        updatingSelection = true
        table.rowSizeStyle = showsThumbnails ? .custom : .medium
        if showsThumbnails { table.rowHeight = 72 }
        table.reloadData()
        if urls.indices.contains(currentIndex) {
            table.selectRowIndexes(IndexSet(integer: currentIndex), byExtendingSelection: false)
        }
        table.layoutSubtreeIfNeeded()
        if anchor < table.numberOfRows {
            let newRow = table.rect(ofRow: anchor)
            restoreScrollOrigin(NSPoint(x: oldOrigin.x, y: newRow.minY + rowOffset * newRow.height))
        }
        updatingSelection = false
        onViewChange?()
        queueThumbnailRefresh()
    }

    private func updateViewButton() {
        let label = showsThumbnails ? L("playlist.view.compact") : L("playlist.view.preview")
        let symbol = showsThumbnails ? "list.bullet" : "list.bullet.rectangle"
        viewButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        viewButton.toolTip = label
        viewButton.setAccessibilityLabel(label)
    }

    func update(urls: [URL], currentIndex: Int) {
        let currentURL = self.urls.indices.contains(self.currentIndex) ? self.urls[self.currentIndex] : nil
        let scrollOrigin = scrollView.contentView.bounds.origin
        let listChanged = self.urls != urls
        updatingSelection = true
        defer { updatingSelection = false }
        if listChanged {
            self.urls = urls
            table.reloadData()
        }
        self.currentIndex = currentIndex
        if urls.indices.contains(currentIndex) {
            if table.selectedRow != currentIndex {
                table.selectRowIndexes(IndexSet(integer: currentIndex), byExtendingSelection: false)
            }
            if !pickingFromList, currentURL != urls[currentIndex] {
                table.scrollRowToVisible(currentIndex)
                return
            }
        } else {
            table.deselectAll(nil)
        }
        if listChanged { restoreScrollOrigin(scrollOrigin) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { urls.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("playlist.hoverRow")
        let view = (tableView.makeView(withIdentifier: identifier, owner: nil) as? SPPlaylistRowView)
            ?? SPPlaylistRowView()
        view.identifier = identifier
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier(showsThumbnails ? "playlist.previewRow" : "playlist.row")
        let cell: NSTableCellView
        let button: NSButton
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView,
           let existing = reused.subviews.compactMap({ $0 as? NSButton }).first {
            cell = reused
            button = existing
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            button = NSButton()
            button.isBordered = false
            button.refusesFirstResponder = true
            button.alignment = .left
            button.lineBreakMode = .byTruncatingMiddle
            button.target = self
            button.action = #selector(playItem(_:))
            button.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(button)
            var textLeading = button.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4)
            if showsThumbnails {
                let preview = NSImageView()
                preview.imageScaling = .scaleProportionallyDown
                preview.contentTintColor = .secondaryLabelColor
                preview.setAccessibilityElement(false)
                preview.wantsLayer = true
                preview.layer?.cornerRadius = 5
                preview.layer?.masksToBounds = true
                preview.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
                preview.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(preview)
                cell.imageView = preview
                textLeading = button.leadingAnchor.constraint(equalTo: preview.trailingAnchor, constant: 10)
                NSLayoutConstraint.activate([
                    preview.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    preview.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    preview.widthAnchor.constraint(equalToConstant: 104),
                    preview.heightAnchor.constraint(equalToConstant: 58)
                ])
            }
            NSLayoutConstraint.activate([
                textLeading,
                button.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                button.topAnchor.constraint(equalTo: cell.topAnchor),
                button.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
            ])
        }
        let filename = urls[row].lastPathComponent
        button.title = filename
        button.toolTip = filename
        if let preview = cell.imageView {
            let url = urls[row]
            preview.image = thumbnailCache.object(forKey: url as NSURL)
                ?? (Self.audioExtensions.contains(url.pathExtension.lowercased()) ? audioPlaceholder : videoPlaceholder)
            queueThumbnailRefresh()
        }
        return cell
    }

    @objc private func queueThumbnailRefresh() {
        guard showsThumbnails, window != nil, !thumbnailRefreshQueued else { return }
        thumbnailRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.thumbnailRefreshQueued = false
            self.loadVisibleThumbnails()
        }
    }

    private func loadVisibleThumbnails() {
        guard showsThumbnails, window != nil else { return }
        let visibleRows = table.rows(in: table.visibleRect)
        guard visibleRows.location < urls.count else { return }
        for row in visibleRows.location..<min(NSMaxRange(visibleRows), urls.count) {
            guard thumbnailRequests.count < 2 else { break }
            let url = urls[row]
            guard thumbnailRequests[url] == nil, thumbnailCache.object(forKey: url as NSURL) == nil,
                  !Self.audioExtensions.contains(url.pathExtension.lowercased()) else { continue }
            thumbnailRequests[url] = SPTimelineThumbnailer.thumbnail(for: url) { [weak self] frame in
                guard let self else { return }
                self.thumbnailRequests.removeValue(forKey: url)
                let image = frame.map { NSImage(cgImage: $0, size: .zero) } ?? self.videoPlaceholder
                self.thumbnailCache.setObject(image, forKey: url as NSURL,
                                              cost: frame.map { $0.bytesPerRow * $0.height } ?? 1)
                let rows = self.table.rows(in: self.table.visibleRect)
                if rows.location < self.urls.count {
                    for row in rows.location..<min(NSMaxRange(rows), self.urls.count) where self.urls[row] == url {
                        let cell = self.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView
                        cell?.imageView?.image = image
                    }
                }
                self.queueThumbnailRefresh()
            }
        }
    }

    private func cancelThumbnailRequests() {
        for request in thumbnailRequests.values { request.shutdown() }
        thumbnailRequests.removeAll()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard !updatingSelection, urls.indices.contains(row), row != currentIndex else { return }
        let url = urls[row]
        DispatchQueue.main.async { [weak self] in
            guard let self, self.table.selectedRow == row, self.urls.indices.contains(row),
                  self.urls[row] == url, self.currentIndex != row, self.window != nil else { return }
            self.pick(url)
        }
    }

    @objc private func playItem(_ sender: NSButton) {
        let row = table.row(for: sender)
        if urls.indices.contains(row) { pick(urls[row]) }
    }

    private func pick(_ url: URL) {
        let origin = scrollView.contentView.bounds.origin
        pickingFromList = true
        defer {
            pickingFromList = false
            restoreScrollOrigin(origin)
        }
        onPlay?(url)
    }

    private func restoreScrollOrigin(_ origin: NSPoint) {
        let clip = scrollView.contentView
        guard clip.bounds.origin != origin else { return }
        let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        clip.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clip)
    }

    @objc private func close() { onClose?() }
}
