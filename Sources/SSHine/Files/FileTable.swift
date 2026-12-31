import AppKit
import SSHineCore
import SwiftUI
import UniformTypeIdentifiers

/// The list of files. AppKit's table, because dragging to and from Finder needs more than SwiftUI's offers.
struct FileTable: NSViewRepresentable {
    let browser: FileBrowser

    func makeCoordinator() -> FileTableController { FileTableController(browser: browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroller = NSScrollView()
        scroller.documentView = context.coordinator.table
        scroller.hasVerticalScroller = true
        scroller.hasHorizontalScroller = true
        scroller.autohidesScrollers = true
        scroller.drawsBackground = false
        return scroller
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(version: browser.version, selection: browser.selection, renaming: browser.renaming)
    }
}

final class FileTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
    let table = FileTableView()
    private let browser: FileBrowser
    private var version = -1
    private var isUpdating = false
    private let promises = PromiseKeeper()

    init(browser: FileBrowser) {
        self.browser = browser
        super.init()
        for (order, title, width, minimum) in [
            (FileBrowser.Order.name, "Name", 300.0, 140.0), (.size, "Size", 80, 60), (.date, "Modified", 150, 130),
            (.permissions, "Permissions", 95, 80), (.owner, "Owner", 120, 60),
        ] {
            let column = NSTableColumn(identifier: .init(order.rawValue))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.sortDescriptorPrototype = NSSortDescriptor(key: order.rawValue, ascending: order != .size && order != .date)
            if order == .size { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.sortDescriptors = [NSSortDescriptor(key: browser.order.rawValue, ascending: browser.isAscending)]
        table.style = .inset
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autosaveName = "Files"
        table.autosaveTableColumns = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.browser = browser
        browser.list = table
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.setAccessibilityLabel("Files on \(browser.name)")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        promises.browser = browser
    }

    func update(version: Int, selection: Set<RemotePath>, renaming: RemotePath?) {
        isUpdating = true
        if version != self.version {
            self.version = version
            table.reloadData()
        }
        let rows = IndexSet(browser.items.indices.filter { selection.contains(browser.items[$0].path) })
        if rows != table.selectedRowIndexes {
            table.selectRowIndexes(rows, byExtendingSelection: false)
            if let row = rows.first, rows.count == 1 { table.scrollRowToVisible(row) }
        }
        isUpdating = false
        if let renaming { startRenaming(renaming) }
    }

    // MARK: Rows

    func numberOfRows(in tableView: NSTableView) -> Int { browser.items.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let order = FileBrowser.Order(rawValue: column.identifier.rawValue), browser.items.indices.contains(row) else { return nil }
        let item = browser.items[row]
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? FileCell ?? FileCell(order, delegate: self)
        cell.show(item)
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
        column?.identifier.rawValue == FileBrowser.Order.name.rawValue ? browser.items[row].name.text : nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating else { return }
        browser.selection = Set(table.selectedRowIndexes.map { browser.items[$0].path })
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard let new = tableView.sortDescriptors.first, let order = new.key.flatMap(FileBrowser.Order.init) else { return }
        browser.sort(by: order, ascending: new.ascending)
    }

    @objc private func openClicked() { if browser.items.indices.contains(table.clickedRow) { open(browser.items[table.clickedRow]) } }

    private func open(_ item: RemoteItem) { if item.isFolder { browser.open(item.path) } else { browser.downloadSelection() } }

    // MARK: Renaming

    private func startRenaming(_ path: RemotePath) {
        guard let row = browser.items.firstIndex(where: { $0.path == path }),
              let cell = table.view(atColumn: table.column(withIdentifier: .init(FileBrowser.Order.name.rawValue)), row: row, makeIfNecessary: true) as? FileCell,
              let field = cell.textField, field.currentEditor() == nil else { return }
        field.isEditable = true
        table.window?.makeFirstResponder(field)
        // The part before the extension, as in Finder.
        let name = field.stringValue as NSString, stem = (name.deletingPathExtension as NSString).length
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: browser.items[row].isFolder || stem == 0 ? name.length : stem)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation) else { return false }
        control.abortEditing()
        finishRenaming(control)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let path = browser.renaming, text = field.stringValue
        finishRenaming(field)
        if let item = browser.items.first(where: { $0.path == path }) { browser.rename(item, to: text) }
    }

    private func finishRenaming(_ field: NSControl) {
        (field as? NSTextField)?.isEditable = false
        let row = table.row(for: field)
        if browser.items.indices.contains(row) { (field as? NSTextField)?.stringValue = browser.items[row].name.text }
        browser.renaming = nil
        table.window?.makeFirstResponder(table)
    }

    // MARK: Dragging

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? { promises.promise(for: browser.items[row]) }

    /// Onto a folder, or anywhere else for the folder that's open.
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard browser.isReady, info.draggingSource as? NSTableView !== table, !files(info).isEmpty else { return [] }
        if operation != .on || !browser.items.indices.contains(row) || !browser.items[row].isFolder { tableView.setDropRow(-1, dropOperation: .on) }
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let files = files(info)
        browser.upload(files, to: browser.items.indices.contains(row) ? browser.items[row].path : nil)
        return !files.isEmpty
    }

    private func files(_ info: any NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // A click outside the selection is about what was clicked, as everywhere else on a Mac.
        let row = table.clickedRow
        if browser.items.indices.contains(row), !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        func add(_ title: String, isEnabled: Bool = true, _ action: @escaping (FileBrowser) -> Void) {
            let item = NSMenuItem(title: title, action: #selector(runItem), keyEquivalent: "")
            item.target = self
            item.isEnabled = isEnabled
            item.representedObject = action
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        let items = row < 0 ? [] : browser.selectedItems
        if let first = items.first {
            if items.count == 1, first.isFolder { add("Open") { $0.open(first.path) } }
            add("Download…") { $0.downloadSelection() }
            menu.addItem(.separator())
            add("Rename", isEnabled: items.count == 1) { $0.renaming = first.path }
            add("Permissions…") { $0.sheet = .permissions(items) }
            add(items.count == 1 ? "Copy Path" : "Copy Paths") { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(items.map(\.path.text).joined(separator: "\n"), forType: .string)
            }
            menu.addItem(.separator())
            add("Delete…") { $0.deleting = items }
        } else {
            add("New Folder…") { $0.sheet = .newFolder }
            add("Upload…") { $0.chooseUpload() }
            add("Reload") { $0.reload() }
        }
    }

    @objc private func runItem(_ item: NSMenuItem) { (item.representedObject as? (FileBrowser) -> Void)?(browser) }
}

/// Keys that work in the list as they do in Finder.
final class FileTableView: NSTableView {
    weak var browser: FileBrowser?

    override func keyDown(with event: NSEvent) {
        guard let browser else { return super.keyDown(with: event) }
        let command = event.modifierFlags.contains(.command)
        switch (event.specialKey, command) {
        case (.carriageReturn?, false), (.enter?, false): if browser.selection.count == 1 { browser.renaming = browser.selection.first }
        case (.delete?, true): if !browser.selection.isEmpty { browser.deleting = browser.selectedItems }
        case (.upArrow?, true): browser.goUp()
        case (.downArrow?, true): if let item = browser.selectedItems.first, item.isFolder { browser.open(item.path) }
        default: super.keyDown(with: event)
        }
    }

    /// The keyboard belongs here once the files are shown, unless someone has gone elsewhere with it in the meantime.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Names give way first, so that the other columns fit once the size is known.
        Task { sizeToFit() }
        guard let window, window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }

    /// Only the row that's clicked twice opens, not one that's being renamed.
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        (responder as? NSTextField)?.isEditable ?? super.validateProposedFirstResponder(responder, for: event)
    }
}

private final class FileCell: NSTableCellView {
    private let order: FileBrowser.Order

    override var backgroundStyle: NSView.BackgroundStyle { didSet { colourText() } }

    private func colourText() {
        guard order != .name else { return }
        textField?.textColor = backgroundStyle == .emphasized ? .white.withAlphaComponent(0.9) : NSColor(Color.quietText)
    }

    init(_ order: FileBrowser.Order, delegate: any NSTextFieldDelegate) {
        self.order = order
        super.init(frame: .zero)
        identifier = .init(order.rawValue)
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        var constraints = [label.centerYAnchor.constraint(equalTo: centerYAnchor), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)]
        if order == .name {
            label.delegate = delegate
            label.focusRingType = .exterior
            let image = NSImageView()
            // The cell says what it is.
            image.setAccessibilityElement(false)
            image.translatesAutoresizingMaskIntoConstraints = false
            addSubview(image)
            imageView = image
            constraints += [image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), image.centerYAnchor.constraint(equalTo: centerYAnchor),
                            image.widthAnchor.constraint(equalToConstant: 18), image.heightAnchor.constraint(equalToConstant: 18),
                            label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)]
        } else {
            colourText()
            label.font = order == .permissions ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            if order == .size { label.alignment = .right }
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    /// Only the icon and the name are dragged. The whole row would shrink to a thin line on its way to Finder.
    override var draggingImageComponents: [NSDraggingImageComponent] { order == .name ? super.draggingImageComponents : [] }

    func show(_ item: RemoteItem) {
        let text = switch order {
        case .name: item.name.text
        case .size: item.isFolder || item.real.size == nil ? "–" : Int64(clamping: item.real.size ?? 0).formatted(.byteCount(style: .file))
        case .date: item.attributes.date?.formatted(date: .abbreviated, time: .shortened) ?? ""
        case .permissions: item.attributes.permissionText
        case .owner: item.owner
        }
        // A cell that's being typed in keeps what was typed.
        if textField?.currentEditor() == nil { textField?.stringValue = text }
        imageView?.image = FileIcons.icon(for: item)
        toolTip = item.isLink ? item.destination == nil ? "\(item.name.text)\nA link that leads nowhere" : "\(item.name.text)\nA link" : order == .name || order == .owner ? text : nil
        alphaValue = item.name.isHidden || item.isLink && item.destination == nil ? 0.6 : 1
        setAccessibilityLabel(order == .name ? "\(text), \(item.isLink ? "link to a " : "")\(item.isFolder ? "folder" : "file")" : text)
    }
}

/// The icons Finder would use, by extension.
private enum FileIcons {
    private static var known: [String: NSImage] = [:]

    static func icon(for item: RemoteItem) -> NSImage {
        let kind = item.isFolder ? "/" : (item.name.text as NSString).pathExtension.lowercased(), key = kind + (item.isLink ? "→" : "")
        if let icon = known[key] { return icon }
        var icon = NSWorkspace.shared.icon(for: item.isFolder ? .folder : UTType(filenameExtension: kind) ?? .data)
        if item.isLink { icon = linked(icon) }
        known[key] = icon
        return icon
    }

    private static func linked(_ icon: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 36, height: 36), flipped: false) { area in
            icon.draw(in: area)
            let badge = NSImage(systemSymbolName: "arrow.up.right.square.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .bold).applying(.init(paletteColors: [.white, .darkGray])))
            badge?.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            return true
        }
    }
}

/// Hands files over to Finder. Finder asks for them once they've been dropped, and says where they should go.
private final class PromiseKeeper: NSObject, NSFilePromiseProviderDelegate {
    weak var browser: FileBrowser?
    /// A few at a time, however many were dragged.
    private let queue = OperationQueue()

    override init() {
        super.init()
        queue.maxConcurrentOperationCount = 3
    }

    func promise(for item: RemoteItem) -> NSFilePromiseProvider {
        let type = item.isFolder ? UTType.folder : UTType(filenameExtension: (item.name.text as NSString).pathExtension) ?? .data
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = item
        return provider
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { (provider.userInfo as? RemoteItem)?.name.text ?? "file" }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void) {
        let item = provider.userInfo as? RemoteItem, isOver = DispatchSemaphore(value: 0), result = Failure()
        Task { @MainActor in
            guard let item, let browser else { result.error = CocoaError(.fileNoSuchFile); isOver.signal(); return }
            browser.download(item, as: url) { result.error = $0; isOver.signal() }
        }
        // Holds up the queue, which is what keeps it to a few at a time.
        isOver.wait()
        completionHandler(result.error)
    }

    private nonisolated final class Failure: @unchecked Sendable { var error: (any Error)? }
}
