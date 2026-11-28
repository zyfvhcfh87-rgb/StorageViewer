import Darwin
import Foundation

public enum TreeEditError: LocalizedError, Equatable {
    case emptyName
    case slashInName
    case missingItem
    case cannotPasteHere
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "The name can’t be empty."
        case .slashInName:
            return "The name can’t contain /."
        case .missingItem:
            return "That item is no longer in this scan."
        case .cannotPasteHere:
            return "A folder can’t be pasted into itself."
        case .failed(let message):
            return message
        }
    }
}

public enum TreeEditor {
    public struct CopyRequest: Sendable {
        public var sourceURL: URL
        public var expectedFileID: FileIdentity?
        public var destinationFolderURL: URL
        public var preferredName: String
        public var isDirectory: Bool
    }

    public struct TrashRequest: Sendable {
        public var sourceURL: URL
        public var expectedFileID: FileIdentity?
    }

    public static func url(of node: FileNode, rootURL: URL) -> URL {
        var names: [String] = []
        var current: FileNode? = node
        while let item = current, item.parent != nil {
            names.append(item.name)
            current = item.parent
        }
        return names.reversed().reduce(rootURL) { $0.appendingPathComponent($1) }
    }

    public static func canPaste(_ copied: FileNode, onto target: FileNode) -> Bool {
        guard copied.parent != nil, let destination = receiver(for: target) else { return false }
        if copied.isDirectory && copied.contains(destination) { return false }
        return true
    }

    public static func rename(_ node: FileNode, to rawName: String, rootURL: URL) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw TreeEditError.emptyName }
        if name.contains("/") { throw TreeEditError.slashInName }
        guard let parent = node.parent else { throw TreeEditError.missingItem }
        if name == node.name { return }

        let source = try requireSameFile(url: url(of: node, rootURL: rootURL), expected: node.fileID)
        let destination = parentURL(of: node, rootURL: rootURL).appendingPathComponent(name)
        var destInfo = stat()
        if lstat(destination.path, &destInfo) == 0, FileIdentity(destInfo) != source.identity {
            throw TreeEditError.failed("“\(name)” is already in this folder.")
        }
        do {
            try FileManager.default.moveItem(at: source.url, to: destination)
        } catch {
            throw TreeEditError.failed((error as NSError).localizedDescription)
        }

        let oldCategory = node.category
        node.name = name
        if !node.isDirectory {
            let newCategory = FileCategory.classify(name: name)
            node.category = newCategory
            if newCategory != oldCategory && node.byteSize > 0 {
                var delta = CategoryMix.zero
                delta.add(oldCategory, bytes: -node.byteSize)
                delta.add(newCategory, bytes: node.byteSize)
                propagate(mixDelta: delta, byteDelta: 0, fileDelta: 0, from: parent, changedChild: node)
            } else {
                reposition(node, in: parent)
            }
        } else {
            reposition(node, in: parent)
        }
    }

    public static func prepareDuplicate(_ node: FileNode, rootURL: URL) throws -> (request: CopyRequest, folder: FileNode) {
        guard let parent = node.parent else { throw TreeEditError.missingItem }
        let request = CopyRequest(
            sourceURL: url(of: node, rootURL: rootURL),
            expectedFileID: node.fileID,
            destinationFolderURL: url(of: parent, rootURL: rootURL),
            preferredName: node.name,
            isDirectory: node.isDirectory
        )
        return (request, parent)
    }

    public static func preparePaste(_ copied: FileNode, onto target: FileNode, rootURL: URL) throws -> (request: CopyRequest, folder: FileNode) {
        guard copied.parent != nil, let destination = receiver(for: target) else {
            throw TreeEditError.missingItem
        }
        if copied.isDirectory && copied.contains(destination) {
            throw TreeEditError.cannotPasteHere
        }
        let request = CopyRequest(
            sourceURL: url(of: copied, rootURL: rootURL),
            expectedFileID: copied.fileID,
            destinationFolderURL: url(of: destination, rootURL: rootURL),
            preferredName: copied.name,
            isDirectory: copied.isDirectory
        )
        return (request, destination)
    }

    public static func prepareTrash(_ node: FileNode, rootURL: URL) throws -> TrashRequest {
        guard node.parent != nil else { throw TreeEditError.missingItem }
        return TrashRequest(
            sourceURL: url(of: node, rootURL: rootURL),
            expectedFileID: node.fileID
        )
    }

    /// Runs filesystem verification, copy, and (for directories) scanning — safe to execute off the main thread.
    public static func performCopyOnDisk(_ request: CopyRequest) throws -> FileNode {
        let source = try requireSameFile(url: request.sourceURL, expected: request.expectedFileID)
        let name = uniqueName(in: request.destinationFolderURL, preferred: request.preferredName, isDirectory: request.isDirectory)
        let destination = request.destinationFolderURL.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: source.url, to: destination)
        } catch {
            throw TreeEditError.failed((error as NSError).localizedDescription)
        }

        if request.isDirectory {
            let outcome = DirectoryScanner.scan(url: destination, displayName: name)
            guard let scanned = outcome.root else {
                try? FileManager.default.trashItem(at: destination, resultingItemURL: nil)
                throw TreeEditError.failed("The copy was made, but macOS wouldn’t let StorageViewer read it.")
            }
            return scanned
        } else {
            var info = stat()
            guard lstat(destination.path, &info) == 0 else {
                throw TreeEditError.failed("The copy was made, but its size couldn’t be read.")
            }
            return FileNode(
                name: name,
                isDirectory: false,
                byteSize: Int64(info.st_size),
                category: FileCategory.classify(name: name),
                fileID: FileIdentity(info)
            )
        }
    }

    /// Attaches an already-copied node to the in-memory tree and propagates deltas in O(depth).
    public static func attachCopiedNode(_ created: FileNode, to folder: FileNode) {
        insertSorted(created, into: folder)
        created.parent = folder
        propagate(
            mixDelta: created.categoryMix,
            byteDelta: created.byteSize,
            fileDelta: created.fileCount,
            from: folder,
            changedChild: nil
        )
    }

    /// Runs filesystem verification and moves to Trash — safe to execute off the main thread.
    public static func performTrashOnDisk(_ request: TrashRequest) throws {
        let source = try requireSameFile(url: request.sourceURL, expected: request.expectedFileID)
        do {
            try FileManager.default.trashItem(at: source.url, resultingItemURL: nil)
        } catch {
            throw TreeEditError.failed((error as NSError).localizedDescription)
        }
    }

    /// Removes a trashed node from the in-memory tree and propagates deltas in O(depth).
    public static func detachTrashedNode(_ node: FileNode) {
        guard let parent = node.parent else { return }
        let mixDelta = node.categoryMix.negated
        let byteDelta = -node.byteSize
        let fileDelta = -node.fileCount
        parent.children.removeAll { $0.id == node.id }
        node.parent = nil
        propagate(mixDelta: mixDelta, byteDelta: byteDelta, fileDelta: fileDelta, from: parent, changedChild: nil)
    }

    @discardableResult
    public static func duplicate(_ node: FileNode, rootURL: URL) throws -> FileNode {
        let (request, parent) = try prepareDuplicate(node, rootURL: rootURL)
        let created = try performCopyOnDisk(request)
        attachCopiedNode(created, to: parent)
        return created
    }

    @discardableResult
    public static func paste(_ copied: FileNode, onto target: FileNode, rootURL: URL) throws -> FileNode {
        let (request, destination) = try preparePaste(copied, onto: target, rootURL: rootURL)
        let created = try performCopyOnDisk(request)
        attachCopiedNode(created, to: destination)
        return created
    }

    public static func trash(_ node: FileNode, rootURL: URL) throws {
        let request = try prepareTrash(node, rootURL: rootURL)
        try performTrashOnDisk(request)
        detachTrashedNode(node)
    }

    private struct LocatedFile {
        var url: URL
        var identity: FileIdentity
    }

    /// The path still has to be the file that was scanned.
    private static func requireSameFile(url source: URL, expected: FileIdentity?) throws -> LocatedFile {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            throw TreeEditError.failed("That item changed on disk. Scan again.")
        }
        let identity = FileIdentity(info)
        if let recorded = expected, recorded != identity {
            throw TreeEditError.failed("That item changed on disk. Scan again.")
        }
        return LocatedFile(url: source, identity: identity)
    }

    private static func receiver(for target: FileNode) -> FileNode? {
        target.isDirectory ? target : target.parent
    }

    private static func parentURL(of node: FileNode, rootURL: URL) -> URL {
        guard let parent = node.parent else { return rootURL }
        return url(of: parent, rootURL: rootURL)
    }

    private static func propagate(
        mixDelta: CategoryMix,
        byteDelta: Int64,
        fileDelta: Int,
        from folder: FileNode,
        changedChild: FileNode?
    ) {
        var current: FileNode? = folder
        var childToReposition = changedChild
        while let node = current {
            if node.isDirectory {
                var mix = node.categoryMix
                mix.applyDelta(mixDelta)
                node.categoryMix = mix
                if byteDelta != 0 {
                    node.byteSize = max(0, node.byteSize + byteDelta)
                }
                if fileDelta != 0 {
                    node.fileCount = max(0, node.fileCount + fileDelta)
                }
                node.category = mix.dominantCategory
                if let child = childToReposition {
                    reposition(child, in: node)
                }
            }
            childToReposition = (byteDelta != 0) ? node : nil
            current = node.parent
        }
    }

    @inline(__always)
    private static func comesBefore(_ lhs: FileNode, _ rhs: FileNode) -> Bool {
        if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }
        return lhs.name < rhs.name
    }

    /// Inserts a node into an already-sorted children array in O(log N) search + single shift.
    private static func insertSorted(_ node: FileNode, into folder: FileNode) {
        var lo = 0
        var hi = folder.children.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if comesBefore(folder.children[mid], node) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        folder.children.insert(node, at: lo)
    }

    /// Moves a single changed child back to its sorted position without re-sorting the whole folder.
    private static func reposition(_ child: FileNode, in folder: FileNode) {
        guard folder.children.count > 1,
              let index = folder.children.firstIndex(where: { $0 === child }) else { return }
        var i = index
        while i > 0 && comesBefore(folder.children[i], folder.children[i - 1]) {
            folder.children.swapAt(i, i - 1)
            i -= 1
        }
        while i + 1 < folder.children.count && comesBefore(folder.children[i + 1], folder.children[i]) {
            folder.children.swapAt(i, i + 1)
            i += 1
        }
    }

    static func uniqueName(in directory: URL, preferred: String, isDirectory: Bool) -> String {
        if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(preferred).path) {
            return preferred
        }
        let ext = (preferred as NSString).pathExtension
        let stem = (!isDirectory && !ext.isEmpty) ? (preferred as NSString).deletingPathExtension : preferred
        func joined(_ stem: String) -> String {
            (!isDirectory && !ext.isEmpty) ? "\(stem).\(ext)" : stem
        }
        var number = 1
        while true {
            let candidate = joined(number == 1 ? "\(stem) copy" : "\(stem) copy \(number)")
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
                return candidate
            }
            number += 1
        }
    }
}
