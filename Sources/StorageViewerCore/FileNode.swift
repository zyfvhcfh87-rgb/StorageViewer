import Darwin
import Foundation

/// Device and inode of the file that was scanned.
/// Rename, copy, and Trash use this so a newer file that reused the name is left alone.
public struct FileIdentity: Equatable, Sendable {
    public var device: UInt64
    public var inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    public init(_ info: stat) {
        device = UInt64(UInt32(truncatingIfNeeded: info.st_dev))
        inode = UInt64(truncatingIfNeeded: info.st_ino)
    }
}

/// Compact inline byte totals for the seven file categories.
/// Avoids allocating a heap Dictionary for every file and folder.
public struct CategoryMix: Equatable, Sendable {
    public var code: Int64 = 0
    public var images: Int64 = 0
    public var video: Int64 = 0
    public var audio: Int64 = 0
    public var archives: Int64 = 0
    public var documents: Int64 = 0
    public var other: Int64 = 0

    public static let zero = CategoryMix()

    public init() {}

    public init(single category: FileCategory, bytes: Int64) {
        self[category] = bytes
    }

    public subscript(_ category: FileCategory) -> Int64 {
        get {
            switch category {
            case .code: code
            case .images: images
            case .video: video
            case .audio: audio
            case .archives: archives
            case .documents: documents
            case .other: other
            }
        }
        set {
            switch category {
            case .code: code = newValue
            case .images: images = newValue
            case .video: video = newValue
            case .audio: audio = newValue
            case .archives: archives = newValue
            case .documents: documents = newValue
            case .other: other = newValue
            }
        }
    }

    public mutating func add(_ category: FileCategory, bytes: Int64) {
        switch category {
        case .code: code += bytes
        case .images: images += bytes
        case .video: video += bytes
        case .audio: audio += bytes
        case .archives: archives += bytes
        case .documents: documents += bytes
        case .other: other += bytes
        }
    }

    public mutating func add(_ other: CategoryMix) {
        code += other.code
        images += other.images
        video += other.video
        audio += other.audio
        archives += other.archives
        documents += other.documents
        self.other += other.other
    }

    public mutating func applyDelta(_ delta: CategoryMix) {
        code = max(0, code + delta.code)
        images = max(0, images + delta.images)
        video = max(0, video + delta.video)
        audio = max(0, audio + delta.audio)
        archives = max(0, archives + delta.archives)
        documents = max(0, documents + delta.documents)
        other = max(0, other + delta.other)
    }

    public var negated: CategoryMix {
        var copy = CategoryMix()
        copy.code = -code
        copy.images = -images
        copy.video = -video
        copy.audio = -audio
        copy.archives = -archives
        copy.documents = -documents
        copy.other = -other
        return copy
    }

    public var dominantCategory: FileCategory {
        var best = FileCategory.other
        var bestValue: Int64 = 0
        if code > bestValue { bestValue = code; best = .code }
        if images > bestValue { bestValue = images; best = .images }
        if video > bestValue { bestValue = video; best = .video }
        if audio > bestValue { bestValue = audio; best = .audio }
        if archives > bestValue { bestValue = archives; best = .archives }
        if documents > bestValue { bestValue = documents; best = .documents }
        if other > bestValue { bestValue = other; best = .other }
        return bestValue > 0 ? best : .other
    }

    public func asDictionary() -> [FileCategory: Int64] {
        var dict: [FileCategory: Int64] = [:]
        if code != 0 { dict[.code] = code }
        if images != 0 { dict[.images] = images }
        if video != 0 { dict[.video] = video }
        if audio != 0 { dict[.audio] = audio }
        if archives != 0 { dict[.archives] = archives }
        if documents != 0 { dict[.documents] = documents }
        if other != 0 { dict[.other] = other }
        return dict
    }

    public static func from(_ dict: [FileCategory: Int64]) -> CategoryMix {
        var mix = CategoryMix()
        for (kind, bytes) in dict {
            mix[kind] = bytes
        }
        return mix
    }
}

/// Directory-only metadata so leaf files (~90% of nodes) carry zero extra allocation.
private final class DirectoryMeta {
    var mix: CategoryMix
    var fileCount: Int

    init(mix: CategoryMix = .zero, fileCount: Int = 0) {
        self.mix = mix
        self.fileCount = fileCount
    }
}

/// A folder or file in the scanned tree.
/// Reference type so browsing a large disk does not copy the whole tree on every click.
public final class FileNode: Identifiable, @unchecked Sendable {
    public let id: UUID
    public var name: String
    public var byteSize: Int64
    private var fileInode: UInt64
    public var children: [FileNode]
    private var directoryMeta: DirectoryMeta?
    public internal(set) weak var parent: FileNode?
    private var fileDevice: UInt32
    public let isDirectory: Bool
    public var category: FileCategory
    private var hasFileID: Bool

    /// Nil when the scan could not read an identity. Edits then still use the path.
    public var fileID: FileIdentity? {
        get {
            guard hasFileID else { return nil }
            return FileIdentity(device: UInt64(fileDevice), inode: fileInode)
        }
        set {
            if let value = newValue {
                fileDevice = UInt32(truncatingIfNeeded: value.device)
                fileInode = value.inode
                hasFileID = true
            } else {
                fileDevice = 0
                fileInode = 0
                hasFileID = false
            }
        }
    }

    /// Recursive count of non-directory files under this item (1 for a file itself).
    public internal(set) var fileCount: Int {
        get {
            isDirectory ? (directoryMeta?.fileCount ?? 0) : 1
        }
        set {
            if isDirectory {
                if let meta = directoryMeta {
                    meta.fileCount = newValue
                } else {
                    directoryMeta = DirectoryMeta(fileCount: newValue)
                }
            }
        }
    }

    /// Compact inline category totals. Leaf files derive it without storing extra memory.
    public internal(set) var categoryMix: CategoryMix {
        get {
            if isDirectory {
                return directoryMeta?.mix ?? .zero
            }
            return CategoryMix(single: category, bytes: byteSize)
        }
        set {
            if isDirectory {
                if let meta = directoryMeta {
                    meta.mix = newValue
                } else {
                    directoryMeta = DirectoryMeta(mix: newValue)
                }
            }
        }
    }

    /// Bytes of each file type inside this item. Kept in step when a file is renamed, copied, or trashed.
    public var subtreeMix: [FileCategory: Int64] {
        get {
            if isDirectory {
                return (directoryMeta?.mix ?? .zero).asDictionary()
            }
            return [category: byteSize]
        }
        set {
            if isDirectory {
                categoryMix = CategoryMix.from(newValue)
            }
        }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        isDirectory: Bool,
        byteSize: Int64,
        category: FileCategory,
        children: [FileNode] = [],
        fileID: FileIdentity? = nil
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.byteSize = byteSize
        self.category = category
        self.children = children
        self.directoryMeta = isDirectory ? DirectoryMeta() : nil
        if let fileID {
            self.fileDevice = UInt32(truncatingIfNeeded: fileID.device)
            self.fileInode = fileID.inode
            self.hasFileID = true
        } else {
            self.fileDevice = 0
            self.fileInode = 0
            self.hasFileID = false
        }
    }

    internal init(
        id: UUID,
        name: String,
        isDirectory: Bool,
        byteSize: Int64,
        category: FileCategory,
        children: [FileNode],
        mix: CategoryMix,
        fileCount: Int,
        fileID: FileIdentity?
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.byteSize = byteSize
        self.category = category
        self.children = children
        self.directoryMeta = isDirectory ? DirectoryMeta(mix: mix, fileCount: fileCount) : nil
        if let fileID {
            self.fileDevice = UInt32(truncatingIfNeeded: fileID.device)
            self.fileInode = fileID.inode
            self.hasFileID = true
        } else {
            self.fileDevice = 0
            self.fileInode = 0
            self.hasFileID = false
        }
    }

    /// Parent links are weak, so they have to be wired after the root is retained.
    /// A weak reference formed inside `init` is dropped immediately.
    public func linkParents() {
        guard isDirectory else { return }
        var mix = CategoryMix.zero
        var files = 0
        for child in children {
            child.parent = self
            if child.isDirectory {
                child.linkParents()
                if let childMeta = child.directoryMeta {
                    mix.add(childMeta.mix)
                    files += childMeta.fileCount
                }
            } else {
                mix.add(child.category, bytes: child.byteSize)
                files += 1
            }
        }
        if let meta = directoryMeta {
            meta.mix = mix
            meta.fileCount = files
        } else {
            directoryMeta = DirectoryMeta(mix: mix, fileCount: files)
        }
        category = mix.dominantCategory
    }

    public static func dominantCategory(_ mix: [FileCategory: Int64]) -> FileCategory {
        CategoryMix.from(mix).dominantCategory
    }

    public func contains(_ other: FileNode) -> Bool {
        var cursor: FileNode? = other
        while let node = cursor {
            if node.id == id { return true }
            cursor = node.parent
        }
        return false
    }

    /// Root first, this node last. Walks parent links, so it stays cheap on a large disk.
    public func pathFromRoot() -> [FileNode] {
        var nodes = [self]
        var current = self
        while let parent = current.parent {
            nodes.append(parent)
            current = parent
        }
        return nodes.reversed()
    }
}
