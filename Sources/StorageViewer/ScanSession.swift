import AppKit
import Observation
import os
import StorageViewerCore
import SwiftUI

struct StartPoint: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var url: URL
}

@MainActor
@Observable
final class ScanSession {
    static let defaultFilterRowLimit = 2_000
    static let filterRowStep = 3_000

    var phase: Phase = .empty
    var root: FileNode?
    var rootURL: URL?
    var rootTitle = "Open"
    var filesSeen = 0
    var bytesCounted: Int64 = 0
    var skippedCount = 0
    var navigation: [UUID] = []
    var expanded: Set<UUID> = []
    var selection: UUID?
    private(set) var selectedNode: FileNode?
    var hoveredID: UUID?
    var filter = "" {
        didSet {
            if filter != oldValue {
                filterRowLimit = Self.defaultFilterRowLimit
                scheduleFilterUpdate(debounced: true)
            }
        }
    }
    var listScrollToken = 0
    var focusFilterTick = 0
    var startPoints: [StartPoint] = []
    var copiedNode: FileNode?
    var treeRevision = 0
    var renameTarget: FileNode?
    var treeError: String?
    var busyMessage: String?

    private(set) var cachedChain: [FileNode] = []
    private(set) var listRows: [ListDisplayRow] = []
    private(set) var listHeaderCountText = "0"
    private(set) var filterBrightIDs: Set<UUID>?
    private(set) var filterHasMore = false
    private(set) var isFiltering = false

    private var readyFile: String?
    private var filterRowLimit = ScanSession.defaultFilterRowLimit
    private var filterGeneration = 0
    private var filterTask: Task<Void, Never>?
    private var filterCancelFlag = CancellationFlag()
    private var activeEditCount = 0

    var canGoBack: Bool { history.canGoBack }
    var canGoForward: Bool { history.canGoForward }

    private var history = FolderHistory<BrowsePlace>()
    private var generation = 0
    private var cancelFlag = CancellationFlag()
    private var didConsumeLaunch = false

    enum Phase: Equatable {
        case empty
        case scanning
        case ready
        case cancelled
        case permissionDenied
        case missing
    }

    init() {
        startPoints = [
            StartPoint(
                id: "home",
                title: "Home",
                url: FileManager.default.homeDirectoryForCurrentUser
            )
        ]
        refreshStartPoints()
    }

    var canGoUp: Bool { cachedChain.count > 1 }
    var chain: [FileNode] { cachedChain }
    var current: FileNode? { cachedChain.last }

    var statusLine: String {
        var parts = ["\(ByteFormat.count(filesSeen)) files", ByteFormat.bytes(bytesCounted)]
        if skippedCount > 0 {
            parts.append("\(ByteFormat.count(skippedCount)) unreadable")
        }
        return parts.joined(separator: "  ·  ")
    }

    func consumeLaunchArgumentsIfNeeded() {
        guard !didConsumeLaunch else { return }
        didConsumeLaunch = true
        let args = CommandLine.arguments
        readyFile = value(after: "--ready-file", in: args)
        if let path = value(after: "--scan", in: args) {
            startScan(URL(fileURLWithPath: path))
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Scan"
        panel.message = "Choose a folder to measure"
        panel.directoryURL = rootURL ?? FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startScan(url)
    }

    func rescan() {
        guard let rootURL else { return }
        startScan(rootURL)
    }

    func startScan(_ url: URL) {
        cancelFlag.cancel()
        filterTask?.cancel()
        filterTask = nil
        filterCancelFlag.cancel()

        let flag = CancellationFlag()
        cancelFlag = flag
        generation += 1
        let generation = generation
        let displayName = Self.displayName(for: url)

        // Release the old million-node tree on a background thread so starting a scan never stutters the UI.
        let oldRoot = root
        phase = .scanning
        root = nil
        cachedChain = []
        listRows = []
        listHeaderCountText = "0"
        filterBrightIDs = nil
        filterHasMore = false
        isFiltering = false
        rootURL = url
        rootTitle = displayName
        navigation = []
        expanded = []
        selection = nil
        selectedNode = nil
        hoveredID = nil
        hoveredNode = nil
        copiedNode = nil
        renameTarget = nil
        busyMessage = nil
        activeEditCount = 0
        filesSeen = 0
        bytesCounted = 0
        skippedCount = 0
        history.clear()

        if let oldRoot {
            DispatchQueue.global(qos: .utility).async {
                _ = oldRoot
            }
        }
        refreshStartPoints()

        let pipe = ProgressPipe { [weak self] progress in
            guard let self, self.generation == generation else { return }
            self.filesSeen = progress.filesSeen
            self.bytesCounted = progress.bytesCounted
            self.skippedCount = progress.skippedCount
        }

        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                DirectoryScanner.scan(
                    url: url,
                    displayName: displayName,
                    progress: { pipe.send($0) },
                    isCancelled: { flag.isCancelled }
                )
            }.value
            guard self.generation == generation else { return }
            self.apply(outcome)
        }
    }

    func cancel() {
        guard phase == .scanning else { return }
        cancelFlag.cancel()
    }

    static let browse = Animation.spring(response: 0.46, dampingFraction: 0.9)

    func goBack() {
        guard let restored = history.back() else { return }
        show(restored)
    }

    func goForward() {
        guard let restored = history.forward() else { return }
        show(restored)
    }

    func goUp() {
        let nodes = cachedChain
        guard nodes.count > 1 else { return }
        let previous = navigation
        withAnimation(Self.browse) {
            if let leaving = nodes.last {
                expanded.remove(leaving.id)
            }
            let nextChain = Array(nodes.dropLast())
            cachedChain = nextChain
            navigation = nextChain.map(\.id)
            selection = nil
            selectedNode = nil
            hoveredID = nil
            hoveredNode = nil
            noteNavigation(from: previous)
        }
        rebuildUnfilteredRowsIfNeeded()
    }

    func reveal(index: Int) {
        let nodes = cachedChain
        guard index >= 0, index < nodes.count else { return }
        let previous = navigation
        withAnimation(Self.browse) {
            for node in nodes.dropFirst(index + 1) {
                expanded.remove(node.id)
            }
            let nextChain = Array(nodes.prefix(index + 1))
            cachedChain = nextChain
            navigation = nextChain.map(\.id)
            selection = nil
            selectedNode = nil
            hoveredID = nil
            hoveredNode = nil
            noteNavigation(from: previous)
        }
        rebuildUnfilteredRowsIfNeeded()
    }

    func zoom(_ node: FileNode) {
        guard node.isDirectory else {
            selectFromMap(node)
            return
        }
        let path = node.pathFromRoot()
        let previous = navigation
        withAnimation(Self.browse) {
            for folder in path where folder.isDirectory {
                expanded.insert(folder.id)
            }
            cachedChain = path
            navigation = path.map(\.id)
            selection = node.id
            selectedNode = node
            hoveredID = nil
            hoveredNode = nil
            listScrollToken += 1
            noteNavigation(from: previous)
        }
        rebuildUnfilteredRowsIfNeeded()
    }

    func toggleDisclosure(_ node: FileNode) {
        guard node.isDirectory else { return }
        let previous = navigation
        withAnimation(Self.browse) {
            if expanded.contains(node.id) {
                expanded.remove(node.id)
                if currentIsInside(node.id), let parent = node.parent {
                    let parentPath = parent.pathFromRoot()
                    cachedChain = parentPath
                    navigation = parentPath.map(\.id)
                }
            } else {
                let path = node.pathFromRoot()
                for folder in path where folder.isDirectory {
                    expanded.insert(folder.id)
                }
                cachedChain = path
                navigation = path.map(\.id)
                selection = node.id
                selectedNode = node
                listScrollToken += 1
            }
            hoveredID = nil
            hoveredNode = nil
            noteNavigation(from: previous)
        }
        rebuildUnfilteredRowsIfNeeded()
    }

    func selectFromList(_ node: FileNode) {
        if selection != node.id {
            selection = node.id
            selectedNode = node
        }
    }

    func selectFromMap(_ node: FileNode) {
        selection = node.id
        selectedNode = node
        listScrollToken += 1
    }

    func hover(_ node: FileNode?) {
        let nextID = node?.id
        guard hoveredID != nextID else { return }
        hoveredID = nextID
        hoveredNode = node
    }

    func showMoreFilterResults() {
        filterRowLimit += Self.filterRowStep
        scheduleFilterUpdate(debounced: false)
    }

    func canPaste(onto node: FileNode) -> Bool {
        guard let copiedNode else { return false }
        return TreeEditor.canPaste(copiedNode, onto: node)
    }

    func openItem(_ node: FileNode) {
        guard let rootURL else { return }
        let url = TreeEditor.url(of: node, rootURL: rootURL)
        if !NSWorkspace.shared.open(url) {
            treeError = "macOS didn’t open “\(node.name)”."
        }
    }

    func revealInFinder(_ node: FileNode) {
        guard let rootURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([TreeEditor.url(of: node, rootURL: rootURL)])
    }

    func rememberCopy(_ node: FileNode) {
        copiedNode = node
    }

    func beginRename(_ node: FileNode) {
        renameTarget = node
    }

    func commitRename(_ node: FileNode, to name: String) {
        perform {
            try TreeEditor.rename(node, to: name, rootURL: try requireRootURL())
            refreshTree()
        }
    }

    func paste(onto node: FileNode) {
        guard let copiedNode else { return }
        do {
            let (request, destination) = try TreeEditor.preparePaste(copiedNode, onto: node, rootURL: try requireRootURL())
            runBackgroundCopy(request, into: destination, label: copiedNode.name)
        } catch {
            treeError = error.localizedDescription
        }
    }

    func duplicate(_ node: FileNode) {
        do {
            let (request, parent) = try TreeEditor.prepareDuplicate(node, rootURL: try requireRootURL())
            runBackgroundCopy(request, into: parent, label: node.name)
        } catch {
            treeError = error.localizedDescription
        }
    }

    private func runBackgroundCopy(_ request: TreeEditor.CopyRequest, into folder: FileNode, label: String) {
        let activeGeneration = generation
        activeEditCount += 1
        busyMessage = "Copying “\(label)”…"
        Task {
            do {
                let created = try await Task.detached(priority: .userInitiated) {
                    try TreeEditor.performCopyOnDisk(request)
                }.value
                guard self.generation == activeGeneration else { return }
                self.finishBusyEdit()
                TreeEditor.attachCopiedNode(created, to: folder)
                self.revealCreated(created)
            } catch {
                guard self.generation == activeGeneration else { return }
                self.finishBusyEdit()
                self.treeError = error.localizedDescription
            }
        }
    }

    private func finishBusyEdit() {
        activeEditCount = max(0, activeEditCount - 1)
        if activeEditCount == 0 {
            busyMessage = nil
        }
    }

    func confirmTrash(_ node: FileNode) {
        let alert = NSAlert()
        alert.messageText = "Move “\(node.name)” to the Trash?"
        alert.informativeText = "You can put it back from the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let request: TreeEditor.TrashRequest
        do {
            request = try TreeEditor.prepareTrash(node, rootURL: try requireRootURL())
        } catch {
            treeError = error.localizedDescription
            return
        }

        let zoomedInside = cachedChain.contains { $0.id == node.id }
        let fallbackPath = node.parent?.pathFromRoot() ?? []
        let dropCopy = copiedNode.map { node.contains($0) } ?? false
        let previous = navigation
        let activeGeneration = generation
        activeEditCount += 1
        busyMessage = "Moving “\(node.name)” to Trash…"

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try TreeEditor.performTrashOnDisk(request)
                }.value
                guard self.generation == activeGeneration else { return }
                self.finishBusyEdit()
                TreeEditor.detachTrashedNode(node)
                if dropCopy { self.copiedNode = nil }
                if zoomedInside, let root = self.root {
                    let nextChain = fallbackPath.isEmpty ? [root] : fallbackPath
                    self.cachedChain = nextChain
                    self.navigation = nextChain.map(\.id)
                }
                self.expanded.remove(node.id)
                if self.selection == node.id {
                    self.selection = nil
                    self.selectedNode = nil
                }
                if self.hoveredID == node.id {
                    self.hoveredID = nil
                    self.hoveredNode = nil
                }
                self.refreshTree()
                self.noteNavigation(from: previous)
            } catch {
                guard self.generation == activeGeneration else { return }
                self.finishBusyEdit()
                self.treeError = error.localizedDescription
            }
        }
    }

    private func revealCreated(_ node: FileNode) {
        if let parent = node.parent { expanded.insert(parent.id) }
        selection = node.id
        selectedNode = node
        listScrollToken += 1
        refreshTree()
    }

    private func refreshTree() {
        guard let root else { return }
        bytesCounted = root.byteSize
        filesSeen = root.fileCount
        treeRevision += 1
        rebuildChain()
        scheduleFilterUpdate(debounced: false)
    }

    private func requireRootURL() throws -> URL {
        guard let rootURL else { throw TreeEditError.missingItem }
        return rootURL
    }

    private func perform(_ work: () throws -> Void) {
        do {
            try work()
        } catch {
            treeError = error.localizedDescription
        }
    }

    private weak var hoveredNode: FileNode?

    var footerText: String {
        if let busyMessage {
            return busyMessage
        }
        if let node = hoveredNode {
            let kind = node.isDirectory ? "folder" : node.category.rawValue
            return "\(node.name)  ·  \(ByteFormat.bytes(node.byteSize))  ·  \(kind)"
        }
        if let rootURL {
            return rootURL.path
        }
        return "Logical size. Folders add up their contents."
    }

    private func apply(_ outcome: ScanOutcome) {
        filesSeen = outcome.filesSeen
        bytesCounted = outcome.bytesCounted
        skippedCount = outcome.skippedCount
        root = outcome.root
        if let root {
            cachedChain = [root]
            navigation = [root.id]
        } else {
            cachedChain = []
            navigation = []
        }
        expanded = []
        selection = nil
        selectedNode = nil
        hoveredID = nil
        hoveredNode = nil
        if root != nil {
            history.reset(to: place)
        } else {
            history.clear()
        }
        if outcome.cancelled {
            phase = .cancelled
        } else if outcome.missing {
            phase = .missing
        } else if outcome.rootDenied || outcome.root == nil {
            phase = .permissionDenied
        } else {
            phase = .ready
        }
        scheduleFilterUpdate(debounced: false)
        writeReadyFile(outcome)
    }

    private func rebuildChain() {
        guard let root else {
            cachedChain = []
            return
        }
        var nodes = [root]
        var cursor = root
        for id in navigation.dropFirst() {
            guard let next = cursor.children.first(where: { $0.id == id }) else { break }
            nodes.append(next)
            cursor = next
        }
        cachedChain = nodes
    }

    private func rebuildUnfilteredRowsIfNeeded() {
        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty else { return }
        rebuildExpandedListRows()
    }

    private func rebuildExpandedListRows() {
        guard let root else {
            listRows = []
            listHeaderCountText = "0"
            return
        }
        let listed = NameFilter.expandedRows(
            children: root.children,
            expanded: expanded,
            parentSize: root.byteSize
        )
        var display: [ListDisplayRow] = []
        display.reserveCapacity(listed.count)
        for row in listed {
            display.append(ListDisplayRow(kind: .node(row.node), depth: row.depth, parentSize: row.parentSize))
            if row.node.isDirectory, row.node.children.isEmpty, expanded.contains(row.node.id) {
                display.append(ListDisplayRow(kind: .empty(row.node.id), depth: row.depth + 1, parentSize: row.node.byteSize))
            }
        }
        listRows = display
        listHeaderCountText = "\(root.children.count)"
        filterBrightIDs = nil
        filterHasMore = false
        isFiltering = false
    }

    private func scheduleFilterUpdate(debounced: Bool) {
        filterTask?.cancel()
        filterTask = nil
        filterCancelFlag.cancel()

        guard let root else {
            listRows = []
            listHeaderCountText = "0"
            filterBrightIDs = nil
            filterHasMore = false
            isFiltering = false
            return
        }

        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            rebuildExpandedListRows()
            return
        }

        filterGeneration += 1
        let gen = filterGeneration
        let rev = treeRevision
        let limit = filterRowLimit
        let cancelFlag = CancellationFlag()
        filterCancelFlag = cancelFlag
        isFiltering = true

        filterTask = Task { @MainActor in
            if debounced {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled, self.filterGeneration == gen else { return }

            let result = await Task.detached(priority: .userInitiated) {
                NameFilter.search(
                    children: root.children,
                    query: trimmed,
                    parentSize: root.byteSize,
                    rowLimit: limit,
                    isCancelled: { cancelFlag.isCancelled }
                )
            }.value

            guard !Task.isCancelled,
                  !cancelFlag.isCancelled,
                  self.filterGeneration == gen,
                  self.treeRevision == rev,
                  self.root === root else { return }

            var display: [ListDisplayRow] = []
            display.reserveCapacity(result.rows.count)
            for row in result.rows {
                display.append(ListDisplayRow(kind: .node(row.node), depth: row.depth, parentSize: row.parentSize))
            }
            self.listRows = display
            self.listHeaderCountText = "\(result.matchedTopCount) of \(root.children.count)"
            self.filterBrightIDs = result.brightIDs
            self.filterHasMore = result.hasMore
            self.isFiltering = false
        }
    }

    private func writeReadyFile(_ outcome: ScanOutcome) {
        guard let readyFile else { return }
        var lines: [String] = []
        let phaseName: String
        switch phase {
        case .ready: phaseName = "ready"
        case .cancelled: phaseName = "cancelled"
        case .permissionDenied: phaseName = "permissionDenied"
        case .missing: phaseName = "missing"
        case .empty: phaseName = "empty"
        case .scanning: phaseName = "scanning"
        }
        lines.append("phase\t\(phaseName)")
        lines.append("files\t\(outcome.filesSeen)")
        lines.append("bytes\t\(outcome.bytesCounted)")
        lines.append("skipped\t\(outcome.skippedCount)")
        if let root = outcome.root {
            lines.append("root\t\(root.byteSize)\t\(sanitized(root.name))")
            for child in root.children {
                let kind = child.isDirectory ? "dir" : "file"
                lines.append("child\t\(child.byteSize)\t\(kind)\t\(child.category.rawValue)\t\(sanitized(child.name))")
            }
        }
        let data = lines.joined(separator: "\n").appending("\n").data(using: .utf8)
        try? data?.write(to: URL(fileURLWithPath: readyFile), options: .atomic)
    }

    private struct BrowsePlace: Equatable {
        var path: [UUID]
        var expanded: Set<UUID>
        var selection: UUID?
    }

    private var place: BrowsePlace {
        BrowsePlace(path: navigation, expanded: expanded, selection: selection)
    }

    private func noteNavigation(from previous: [UUID]) {
        guard navigation != previous else { return }
        history.push(place)
    }

    private func show(_ place: BrowsePlace) {
        withAnimation(Self.browse) {
            navigation = place.path
            expanded = place.expanded
            selection = place.selection
            hoveredID = nil
            hoveredNode = nil
            rebuildChain()
            selectedNode = resolveNode(for: place.selection)
            listScrollToken += 1
        }
        rebuildUnfilteredRowsIfNeeded()
    }

    private func resolveNode(for id: UUID?) -> FileNode? {
        guard let id, let root else { return nil }
        if let active = cachedChain.last, active.id == id { return active }
        if let active = cachedChain.last, let child = active.children.first(where: { $0.id == id }) {
            return child
        }
        if root.id == id { return root }
        return findNode(id, under: root)
    }

    private func findNode(_ id: UUID, under node: FileNode) -> FileNode? {
        if node.id == id { return node }
        for child in node.children {
            if let found = findNode(id, under: child) { return found }
        }
        return nil
    }

    private func currentIsInside(_ id: UUID) -> Bool {
        var cursor = current
        while let node = cursor {
            if node.id == id { return true }
            cursor = node.parent
        }
        return false
    }

    private func sanitized(_ name: String) -> String {
        name.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    private func refreshStartPoints() {
        Task {
            let loaded = await Task.detached(priority: .utility) {
                Self.makeStartPoints()
            }.value
            if self.startPoints != loaded {
                self.startPoints = loaded
            }
        }
    }

    private static func displayName(for url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        if url.standardizedFileURL.path == home.path { return "Home" }
        if let values = try? url.resourceValues(forKeys: [.isVolumeKey, .volumeNameKey]),
           values.isVolume == true,
           let name = values.volumeName,
           !name.isEmpty {
            return name
        }
        let last = url.lastPathComponent
        if !last.isEmpty { return last }
        return (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Volume"
    }

    nonisolated private static func makeStartPoints() -> [StartPoint] {
        var points = [
            StartPoint(
                id: "home",
                title: "Home",
                url: FileManager.default.homeDirectoryForCurrentUser
            )
        ]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        for volume in volumes {
            let name = (try? volume.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? ""
            let title = name.isEmpty ? (volume.lastPathComponent.isEmpty ? "Volume" : volume.lastPathComponent) : name
            points.append(StartPoint(id: volume.path, title: title, url: volume))
        }
        return points
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        state.withLock { $0 = true }
    }

    var isCancelled: Bool {
        state.withLock { $0 }
    }
}

private final class ProgressPipe: @unchecked Sendable {
    private let handler: @MainActor (ScanProgress) -> Void

    init(handler: @escaping @MainActor (ScanProgress) -> Void) {
        self.handler = handler
    }

    func send(_ progress: ScanProgress) {
        let handler = handler
        Task { @MainActor in
            handler(progress)
        }
    }
}
