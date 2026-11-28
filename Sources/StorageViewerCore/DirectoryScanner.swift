import Darwin
import Foundation
import os

public struct ScanProgress: Sendable {
    public var filesSeen: Int
    public var bytesCounted: Int64
    public var skippedCount: Int

    public init(filesSeen: Int, bytesCounted: Int64, skippedCount: Int) {
        self.filesSeen = filesSeen
        self.bytesCounted = bytesCounted
        self.skippedCount = skippedCount
    }
}

public struct ScanOutcome: Sendable {
    public var root: FileNode?
    public var filesSeen: Int
    public var bytesCounted: Int64
    public var skippedCount: Int
    public var cancelled: Bool
    public var rootDenied: Bool
    public var missing: Bool

    public init(
        root: FileNode?,
        filesSeen: Int,
        bytesCounted: Int64,
        skippedCount: Int,
        cancelled: Bool,
        rootDenied: Bool,
        missing: Bool
    ) {
        self.root = root
        self.filesSeen = filesSeen
        self.bytesCounted = bytesCounted
        self.skippedCount = skippedCount
        self.cancelled = cancelled
        self.rootDenied = rootDenied
        self.missing = missing
    }
}

/// Logical file sizes. A folder's size is the sum of its children.
/// Symlinks are not followed. Other volumes are not entered.
/// Items macOS refuses to read are skipped and counted.
///
/// Directories are listed with `getattrlistbulk` and opened with `openat`
/// from the parent, on a small pool of workers.
public enum DirectoryScanner {
    public static func scan(
        url: URL,
        displayName: String,
        progress: @escaping @Sendable (ScanProgress) -> Void = { _ in },
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> ScanOutcome {
        ParallelScanner(progress: progress, isCancelled: isCancelled).run(url: url, displayName: displayName)
    }
}

private struct PendingDir {
    var name: String
    var denied: Bool
    var fileNodes: [FileNode]
    var fileBytes: Int64
    var fileMix: CategoryMix
    var fileCount: Int
    var childIDs: [Int]
    var mounts: [FileNode]
    var skipped: Int
    var identity: FileIdentity?
}

private enum DirSlot {
    case ready(node: FileNode, files: Int, skipped: Int)
    case pending(PendingDir)
}

private struct ScanJob {
    var id: Int
    var fd: Int32
    var name: String
    var depth: Int
    var identity: FileIdentity?
    /// Set when a folder listing ran out of file handles. The worker opens `resumePath` later.
    var resumePath: String?
    var resumeNames: [String]?
    var attachTo: Int?
}

private final class WorkQueue: @unchecked Sendable {
    private let cond = NSCondition()
    private var jobs: [ScanJob] = []
    private var resumeJobs: [ScanJob] = []
    private var running = 0
    private var accept = true
    private var nextID = 0
    private var closeWaiters = 0

    var totalAssignedIDs: Int {
        cond.lock()
        defer { cond.unlock() }
        return nextID
    }

    /// Takes ownership of `fd`. Returns nil when the scan is stopping; the fd is closed.
    func push(fd: Int32, name: String, depth: Int, identity: FileIdentity?) -> Int? {
        cond.lock()
        defer { cond.unlock() }
        guard accept else {
            close(fd)
            return nil
        }
        let id = nextID
        nextID += 1
        jobs.append(ScanJob(id: id, fd: fd, name: name, depth: depth, identity: identity))
        cond.signal()
        return id
    }

    /// Low priority: file-handle jobs are drained first, which closes folders and frees a slot.
    func pushResume(path: String, names: [String], depth: Int, attachTo: Int) {
        cond.lock()
        defer { cond.unlock() }
        guard accept else { return }
        resumeJobs.append(
            ScanJob(
                id: -1,
                fd: -1,
                name: "",
                depth: depth,
                identity: nil,
                resumePath: path,
                resumeNames: names,
                attachTo: attachTo
            )
        )
        cond.signal()
    }

    /// True when another worker can close a folder. False when waiting would stall the scan.
    func waitForClose() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard accept else { return false }
        let help = running > 1 || !jobs.isEmpty
        if !help { return false }
        closeWaiters += 1
        cond.wait()
        closeWaiters -= 1
        return accept
    }

    func noteClosedIfNeeded() {
        cond.lock()
        if closeWaiters > 0 {
            cond.broadcast()
        }
        cond.unlock()
    }

    func pop() -> ScanJob? {
        cond.lock()
        defer { cond.unlock() }
        while jobs.isEmpty && resumeJobs.isEmpty && running > 0 && accept {
            cond.wait()
        }
        guard accept else { return nil }
        if let job = jobs.popLast() {
            running += 1
            return job
        }
        if let job = resumeJobs.popLast() {
            running += 1
            return job
        }
        return nil
    }

    func complete() {
        cond.lock()
        running -= 1
        if (running == 0 && jobs.isEmpty && resumeJobs.isEmpty) || closeWaiters > 0 {
            cond.broadcast()
        }
        cond.unlock()
    }

    func stop() {
        cond.lock()
        accept = false
        let leftover = jobs
        jobs.removeAll(keepingCapacity: true)
        resumeJobs.removeAll(keepingCapacity: true)
        cond.broadcast()
        cond.unlock()
        for job in leftover where job.fd >= 0 {
            close(job.fd)
        }
    }
}

/// A double-clicked app inherits launchd's soft limit of 256. One wide folder can pass that.
private func raiseOpenFileLimit() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    let hard = limit.rlim_max
    // RLIM_INFINITY is (1<<63)-1. Swift does not import that macro.
    let target: rlim_t = hard >= rlim_t(Int64.max) ? 65_536 : hard
    if limit.rlim_cur >= target { return }
    limit.rlim_cur = target
    _ = setrlimit(RLIMIT_NOFILE, &limit)
}

private final class ScanStats: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var files = 0
    private var bytes: Int64 = 0
    private var skipped = 0
    private var lastReport: UInt64 = 0

    func add(
        files: Int,
        bytes: Int64,
        skipped: Int,
        progress: @escaping @Sendable (ScanProgress) -> Void,
        force: Bool = false
    ) {
        if files == 0 && bytes == 0 && skipped == 0 && !force { return }
        let snapshot: ScanProgress? = lock.withLock {
            self.files += files
            self.bytes += bytes
            self.skipped += skipped
            let now = DispatchTime.now().uptimeNanoseconds
            let due = force || (now &- lastReport) > 80_000_000
            guard due else { return nil }
            lastReport = now
            return ScanProgress(filesSeen: self.files, bytesCounted: self.bytes, skippedCount: self.skipped)
        }
        if let snapshot { progress(snapshot) }
    }
}

private final class ScanBuffer {
    let pointer: UnsafeMutableRawPointer
    let capacity: Int

    init() {
        capacity = 256 * 1024
        pointer = .allocate(byteCount: capacity, alignment: 16)
    }

    deinit {
        pointer.deallocate()
    }
}

private final class WorkerResult: @unchecked Sendable {
    var records: [(Int, DirSlot)] = []
    var resumedChildren: [(Int, [Int])] = []
}

private func workerCount() -> Int {
    // Four workers is the knee on APFS. More threads start fighting over the same metadata.
    max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
}

@inline(__always)
private func makeNodeID(workerSlot: UInt64, sequence: inout UInt64) -> UUID {
    sequence &+= 1
    let value = sequence
    return UUID(uuid: uuid_t(
        UInt8(truncatingIfNeeded: value >> 56),
        UInt8(truncatingIfNeeded: value >> 48),
        UInt8(truncatingIfNeeded: value >> 40),
        UInt8(truncatingIfNeeded: value >> 32),
        UInt8(truncatingIfNeeded: value >> 24),
        UInt8(truncatingIfNeeded: value >> 16),
        UInt8(truncatingIfNeeded: value >> 8),
        UInt8(truncatingIfNeeded: value),
        0, 0, 0, 0, 0, 0, 0,
        UInt8(truncatingIfNeeded: workerSlot)
    ))
}

@inline(__always)
private func sortChildren(_ children: inout [FileNode]) {
    guard children.count > 1 else { return }
    children.sort { lhs, rhs in
        if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }
        return lhs.name < rhs.name
    }
}

private final class ParallelScanner: @unchecked Sendable {
    private let progress: @Sendable (ScanProgress) -> Void
    private let isCancelled: @Sendable () -> Bool
    private let queue = WorkQueue()
    private let stats = ScanStats()
    private var rootDevice: dev_t = 0
    private var rootID = 0
    private var slots: [DirSlot?] = []
    private var assembleSeq: UInt64 = 0

    init(
        progress: @escaping @Sendable (ScanProgress) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        self.progress = progress
        self.isCancelled = isCancelled
    }

    func run(url: URL, displayName: String) -> ScanOutcome {
        raiseOpenFileLimit()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return ScanOutcome(root: nil, filesSeen: 0, bytesCounted: 0, skippedCount: 0, cancelled: false, rootDenied: false, missing: true)
        }
        guard isDirectory.boolValue else {
            return ScanOutcome(root: nil, filesSeen: 0, bytesCounted: 0, skippedCount: 0, cancelled: false, rootDenied: true, missing: false)
        }
        if isCancelled() {
            return ScanOutcome(root: nil, filesSeen: 0, bytesCounted: 0, skippedCount: 0, cancelled: true, rootDenied: false, missing: false)
        }

        let rootFd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if rootFd < 0 {
            let denied = errno == EACCES || errno == EPERM
            return ScanOutcome(
                root: nil,
                filesSeen: 0,
                bytesCounted: 0,
                skippedCount: 0,
                cancelled: false,
                rootDenied: denied || errno != ENOENT,
                missing: errno == ENOENT
            )
        }
        var info = stat()
        var rootIdentity: FileIdentity?
        if fstat(rootFd, &info) == 0 {
            rootDevice = info.st_dev
            rootIdentity = FileIdentity(info)
        }
        guard let id = queue.push(fd: rootFd, name: displayName, depth: 0, identity: rootIdentity) else {
            return ScanOutcome(root: nil, filesSeen: 0, bytesCounted: 0, skippedCount: 0, cancelled: true, rootDenied: false, missing: false)
        }
        rootID = id

        let workers = workerCount()
        let results = (0..<workers).map { _ in WorkerResult() }
        let group = DispatchGroup()
        for index in 0..<workers {
            let result = results[index]
            let workerSlot = UInt64(index + 1)
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                self.worker(slot: workerSlot, result: result)
                group.leave()
            }
        }
        group.wait()

        stats.add(files: 0, bytes: 0, skipped: 0, progress: progress, force: true)

        // Merge thread-local records into a flat array without any locks.
        let totalIDs = queue.totalAssignedIDs
        slots = Array(repeating: nil, count: totalIDs)
        for result in results {
            for (dirID, slot) in result.records {
                if dirID >= 0 && dirID < totalIDs {
                    slots[dirID] = slot
                }
            }
        }
        for result in results {
            for (parentID, extraChildren) in result.resumedChildren {
                if parentID >= 0 && parentID < totalIDs, case .pending(var pending) = slots[parentID] {
                    pending.childIDs.append(contentsOf: extraChildren)
                    slots[parentID] = .pending(pending)
                }
            }
        }

        guard let built = assemble(rootID), !built.denied else {
            let cancelled = isCancelled()
            return ScanOutcome(
                root: nil,
                filesSeen: 0,
                bytesCounted: 0,
                skippedCount: 0,
                cancelled: cancelled,
                rootDenied: !cancelled,
                missing: false
            )
        }

        return ScanOutcome(
            root: built.node,
            filesSeen: built.files,
            bytesCounted: built.node.byteSize,
            skippedCount: built.skipped,
            cancelled: isCancelled(),
            rootDenied: false,
            missing: false
        )
    }

    private func worker(slot workerSlot: UInt64, result: WorkerResult) {
        let buffer = ScanBuffer()
        var seq: UInt64 = 0
        var pendingFiles = 0
        var pendingBytes: Int64 = 0
        var pendingSkipped = 0
        var pendingDirs = 0

        func flushStats(force: Bool = false) {
            if force || pendingDirs >= 32 || pendingFiles >= 512 {
                if pendingFiles > 0 || pendingBytes > 0 || pendingSkipped > 0 {
                    stats.add(files: pendingFiles, bytes: pendingBytes, skipped: pendingSkipped, progress: progress)
                    pendingFiles = 0
                    pendingBytes = 0
                    pendingSkipped = 0
                }
                pendingDirs = 0
            }
        }

        while let job = queue.pop() {
            defer { queue.complete() }
            if isCancelled() {
                if job.fd >= 0 { close(job.fd) }
                queue.stop()
                break
            }
            if job.resumePath != nil {
                let resumedSkipped = resume(job, result: result)
                pendingSkipped += resumedSkipped
            } else {
                let delta = consume(job, buffer: buffer, workerSlot: workerSlot, seq: &seq, result: result)
                pendingFiles += delta.files
                pendingBytes += delta.bytes
                pendingSkipped += delta.skipped
            }
            pendingDirs += 1
            flushStats()
        }
        flushStats(force: true)
    }

    private func consume(
        _ job: ScanJob,
        buffer: ScanBuffer,
        workerSlot: UInt64,
        seq: inout UInt64,
        result: WorkerResult
    ) -> (files: Int, bytes: Int64, skipped: Int) {
        defer {
            close(job.fd)
        }
        let dirIdentity = job.identity ?? identity(of: job.fd)

        var fileNodes: [FileNode] = []
        var childIDs: [Int] = []
        var mounts: [FileNode] = []
        var deferred: [String] = []
        var fileMix = CategoryMix.zero
        var fileBytes: Int64 = 0
        var seen = 0
        var skipped = 0

        let status = consumeWithBulk(
            job: job,
            buffer: buffer,
            workerSlot: workerSlot,
            seq: &seq,
            fileNodes: &fileNodes,
            childIDs: &childIDs,
            mounts: &mounts,
            deferred: &deferred,
            fileMix: &fileMix,
            fileBytes: &fileBytes,
            seen: &seen,
            skipped: &skipped
        )

        switch status {
        case .ok:
            break
        case .denied:
            result.records.append((
                job.id,
                .pending(PendingDir(
                    name: job.name,
                    denied: true,
                    fileNodes: [],
                    fileBytes: 0,
                    fileMix: .zero,
                    fileCount: 0,
                    childIDs: [],
                    mounts: [],
                    skipped: 1,
                    identity: dirIdentity
                ))
            ))
            return (0, 0, 1)
        case .fallback:
            fileNodes.removeAll(keepingCapacity: true)
            childIDs.removeAll(keepingCapacity: true)
            mounts.removeAll(keepingCapacity: true)
            deferred.removeAll(keepingCapacity: true)
            fileMix = .zero
            fileBytes = 0
            seen = 0
            skipped = 0
            let fallbackOK = consumeWithFallback(
                job: job,
                workerSlot: workerSlot,
                seq: &seq,
                fileNodes: &fileNodes,
                childIDs: &childIDs,
                mounts: &mounts,
                deferred: &deferred,
                fileMix: &fileMix,
                fileBytes: &fileBytes,
                seen: &seen,
                skipped: &skipped
            )
            if !fallbackOK {
                result.records.append((
                    job.id,
                    .pending(PendingDir(
                        name: job.name,
                        denied: true,
                        fileNodes: [],
                        fileBytes: 0,
                        fileMix: .zero,
                        fileCount: 0,
                        childIDs: [],
                        mounts: [],
                        skipped: 1,
                        identity: dirIdentity
                    ))
                ))
                return (0, 0, 1)
            }
        }

        if !deferred.isEmpty {
            if let dirPath = path(of: job.fd) {
                queue.pushResume(path: dirPath, names: deferred, depth: job.depth, attachTo: job.id)
            } else {
                skipped += deferred.count
            }
        }

        // Leaf directory fast path: build, sort, and wire parents right here in parallel!
        if childIDs.isEmpty && deferred.isEmpty {
            if !mounts.isEmpty {
                fileNodes.append(contentsOf: mounts)
            }
            sortChildren(&fileNodes)
            let node = FileNode(
                id: makeNodeID(workerSlot: workerSlot, sequence: &seq),
                name: job.name,
                isDirectory: true,
                byteSize: fileBytes,
                category: fileMix.dominantCategory,
                children: fileNodes,
                mix: fileMix,
                fileCount: seen,
                fileID: dirIdentity
            )
            for child in fileNodes {
                child.parent = node
            }
            result.records.append((job.id, .ready(node: node, files: seen, skipped: skipped)))
        } else {
            result.records.append((
                job.id,
                .pending(PendingDir(
                    name: job.name,
                    denied: false,
                    fileNodes: fileNodes,
                    fileBytes: fileBytes,
                    fileMix: fileMix,
                    fileCount: seen,
                    childIDs: childIDs,
                    mounts: mounts,
                    skipped: skipped,
                    identity: dirIdentity
                ))
            ))
        }
        return (seen, fileBytes, skipped)
    }

    private enum ConsumeStatus {
        case ok
        case denied
        case fallback
    }

    private func consumeWithBulk(
        job: ScanJob,
        buffer: ScanBuffer,
        workerSlot: UInt64,
        seq: inout UInt64,
        fileNodes: inout [FileNode],
        childIDs: inout [Int],
        mounts: inout [FileNode],
        deferred: inout [String],
        fileMix: inout CategoryMix,
        fileBytes: inout Int64,
        seen: inout Int,
        skipped: inout Int
    ) -> ConsumeStatus {
        var attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(
            UInt32(ATTR_CMN_RETURNED_ATTRS)
                | UInt32(ATTR_CMN_NAME)
                | UInt32(ATTR_CMN_DEVID)
                | UInt32(ATTR_CMN_ERROR)
                | UInt32(ATTR_CMN_OBJTYPE)
                | UInt32(ATTR_CMN_FILEID)
        )
        attributes.fileattr = attrgroup_t(UInt32(ATTR_FILE_DATALENGTH))

        let childFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let attrSetSize = MemoryLayout<attribute_set_t>.size
        let attrRefSize = MemoryLayout<attrreference_t>.size
        var sawAny = false
        var sawNonEmptyNonDenied = false
        var sawNonDenied = false
        var steps = 0

        while true {
            let count = getattrlistbulk(job.fd, &attributes, buffer.pointer, buffer.capacity, 0)
            if count == 0 { break }
            if count < 0 {
                if !sawAny {
                    if errno == EACCES || errno == EPERM { return .denied }
                    return .fallback
                }
                break
            }
            sawAny = true
            if fileNodes.isEmpty && count > 8 {
                fileNodes.reserveCapacity(Int(count))
            }

            var offset = 0
            for _ in 0..<count {
                steps += 1
                if steps & 4095 == 0, isCancelled() {
                    queue.stop()
                    return .ok
                }

                let base = buffer.pointer.advanced(by: offset)
                let length = Int(base.loadUnaligned(as: UInt32.self))
                if length < 8 || offset + length > buffer.capacity {
                    return childIDs.isEmpty ? .fallback : .ok
                }
                offset += length

                var cursor = 4
                guard cursor + attrSetSize <= length else { continue }
                let returned = base.advanced(by: cursor).loadUnaligned(as: attribute_set_t.self)
                cursor += attrSetSize

                var namePtr: UnsafePointer<CChar>?
                var nameByteLen = 0
                if returned.commonattr & UInt32(ATTR_CMN_NAME) != 0 {
                    guard cursor + attrRefSize <= length else { continue }
                    let referenceOrigin = cursor
                    let reference = base.advanced(by: cursor).loadUnaligned(as: attrreference_t.self)
                    cursor += attrRefSize
                    let nameOffset = referenceOrigin + Int(reference.attr_dataoffset)
                    let attrLen = Int(reference.attr_length)
                    if attrLen > 1, nameOffset >= 0, nameOffset < length {
                        let ptr = base.advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
                        let maxScan = min(attrLen, length - nameOffset)
                        var len = 0
                        while len < maxScan && ptr[len] != 0 { len += 1 }
                        if len > 0 {
                            // Fast skip for "." and ".." without allocating any String.
                            if len == 1 && ptr[0] == 0x2E { continue }
                            if len == 2 && ptr[0] == 0x2E && ptr[1] == 0x2E { continue }
                            namePtr = UnsafePointer(ptr)
                            nameByteLen = len
                        }
                    }
                }

                var hasDevice = false
                var device: dev_t = 0
                if returned.commonattr & UInt32(ATTR_CMN_DEVID) != 0 {
                    guard cursor + 4 <= length else { continue }
                    device = dev_t(base.advanced(by: cursor).loadUnaligned(as: UInt32.self))
                    hasDevice = true
                    cursor += 4
                }

                var objectType: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_OBJTYPE) != 0 {
                    guard cursor + 4 <= length else { continue }
                    objectType = base.advanced(by: cursor).loadUnaligned(as: UInt32.self)
                    cursor += 4
                }

                var hasInode = false
                var inode: UInt64 = 0
                if returned.commonattr & UInt32(ATTR_CMN_FILEID) != 0 {
                    guard cursor + 8 <= length else { continue }
                    inode = base.advanced(by: cursor).loadUnaligned(as: UInt64.self)
                    hasInode = true
                    cursor += 8
                }

                var errorCode: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_ERROR) != 0 {
                    guard cursor + 4 <= length else { continue }
                    errorCode = base.advanced(by: cursor).loadUnaligned(as: UInt32.self)
                    cursor += 4
                }

                var dataLength: Int64 = 0
                if returned.fileattr & UInt32(ATTR_FILE_DATALENGTH) != 0 {
                    guard cursor + 8 <= length else { continue }
                    dataLength = base.advanced(by: cursor).loadUnaligned(as: Int64.self)
                }

                if errorCode == UInt32(EACCES) || errorCode == UInt32(EPERM) || (errorCode != 0 && namePtr == nil) {
                    skipped += 1
                    continue
                }

                sawNonDenied = true
                guard let namePtr, nameByteLen > 0 else { continue }
                sawNonEmptyNonDenied = true

                let entryIdentity: FileIdentity? = (hasDevice && hasInode)
                    ? FileIdentity(device: UInt64(UInt32(truncatingIfNeeded: device)), inode: inode)
                    : nil

                let name = String(cString: namePtr)

                if objectType == vnodeDirectory {
                    if hasDevice && device != rootDevice {
                        mounts.append(FileNode(
                            id: makeNodeID(workerSlot: workerSlot, sequence: &seq),
                            name: name,
                            isDirectory: true,
                            byteSize: 0,
                            category: .other,
                            fileID: entryIdentity
                        ))
                        continue
                    }
                    if job.depth >= 400 {
                        skipped += 1
                        continue
                    }
                    if !deferred.isEmpty {
                        deferred.append(name)
                        continue
                    }
                    let childFd = openat(job.fd, namePtr, childFlags)
                    if childFd < 0 {
                        if errno == EMFILE || errno == ENFILE {
                            deferred.append(name)
                        } else {
                            skipped += 1
                        }
                        continue
                    }
                    if let childID = queue.push(fd: childFd, name: name, depth: job.depth + 1, identity: entryIdentity) {
                        childIDs.append(childID)
                    }
                } else {
                    let size = max(0, dataLength)
                    let rawBytes = UnsafeBufferPointer(
                        start: UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self),
                        count: nameByteLen
                    )
                    let category = FileCategory.classifyUTF8(rawBytes) ?? FileCategory.classify(name: name)
                    fileNodes.append(FileNode(
                        id: makeNodeID(workerSlot: workerSlot, sequence: &seq),
                        name: name,
                        isDirectory: false,
                        byteSize: size,
                        category: category,
                        fileID: entryIdentity
                    ))
                    fileMix.add(category, bytes: size)
                    fileBytes += size
                    seen += 1
                }
            }
        }

        if sawNonDenied && !sawNonEmptyNonDenied && childIDs.isEmpty {
            return .fallback
        }
        return .ok
    }

    private func consumeWithFallback(
        job: ScanJob,
        workerSlot: UInt64,
        seq: inout UInt64,
        fileNodes: inout [FileNode],
        childIDs: inout [Int],
        mounts: inout [FileNode],
        deferred: inout [String],
        fileMix: inout CategoryMix,
        fileBytes: inout Int64,
        seen: inout Int,
        skipped: inout Int
    ) -> Bool {
        guard let dirPath = path(of: job.fd) else { return false }
        let url = URL(fileURLWithPath: dirPath)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        } catch {
            return false
        }

        let childFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        fileNodes.reserveCapacity(names.count)
        for name in names {
            if name == "." || name == ".." { continue }
            var info = stat()
            if lstat(url.appendingPathComponent(name).path, &info) != 0 {
                skipped += 1
                continue
            }
            let mode = info.st_mode & S_IFMT
            let entryIdentity = FileIdentity(info)
            if mode == S_IFDIR {
                if info.st_dev != rootDevice {
                    mounts.append(FileNode(
                        id: makeNodeID(workerSlot: workerSlot, sequence: &seq),
                        name: name,
                        isDirectory: true,
                        byteSize: 0,
                        category: .other,
                        fileID: entryIdentity
                    ))
                    continue
                }
                if job.depth >= 400 {
                    skipped += 1
                    continue
                }
                if !deferred.isEmpty {
                    deferred.append(name)
                    continue
                }
                let childFd = name.withCString { openat(job.fd, $0, childFlags) }
                if childFd < 0 {
                    if errno == EMFILE || errno == ENFILE {
                        deferred.append(name)
                    } else {
                        skipped += 1
                    }
                    continue
                }
                if let childID = queue.push(fd: childFd, name: name, depth: job.depth + 1, identity: entryIdentity) {
                    childIDs.append(childID)
                }
            } else {
                let size = max(0, Int64(info.st_size))
                let category = FileCategory.classify(name: name)
                fileNodes.append(FileNode(
                    id: makeNodeID(workerSlot: workerSlot, sequence: &seq),
                    name: name,
                    isDirectory: false,
                    byteSize: size,
                    category: category,
                    fileID: entryIdentity
                ))
                fileMix.add(category, bytes: size)
                fileBytes += size
                seen += 1
            }
        }
        return true
    }

    /// Opens folders that were deferred when the process was out of file handles.
    private func resume(_ job: ScanJob, result: WorkerResult) -> Int {
        guard let path = job.resumePath, let names = job.resumeNames, let parentID = job.attachTo else { return 0 }
        let childFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var tries = 0
        var totalSkipped = 0
        while true {
            if isCancelled() {
                queue.stop()
                return totalSkipped
            }
            let parent = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if parent < 0 {
                if errno == EMFILE || errno == ENFILE, tries < 64, queue.waitForClose() {
                    tries += 1
                    continue
                }
                totalSkipped += names.count
                return totalSkipped
            }

            var opened: [Int] = []
            var rest: [String] = []
            for (index, name) in names.enumerated() {
                let childFd = name.withCString { openat(parent, $0, childFlags) }
                if childFd < 0 {
                    if errno == EMFILE || errno == ENFILE {
                        rest = Array(names[index...])
                        break
                    }
                    totalSkipped += 1
                    continue
                }
                if let childID = queue.push(fd: childFd, name: name, depth: job.depth + 1, identity: nil) {
                    opened.append(childID)
                }
            }
            close(parent)
            queue.noteClosedIfNeeded()
            if !opened.isEmpty {
                result.resumedChildren.append((parentID, opened))
            }
            guard !rest.isEmpty else { return totalSkipped }
            if !opened.isEmpty {
                queue.pushResume(path: path, names: rest, depth: job.depth, attachTo: parentID)
                return totalSkipped
            }
            tries += 1
            if tries < 64, queue.waitForClose() { continue }
            totalSkipped += rest.count
            return totalSkipped
        }
    }

    private struct Built {
        var node: FileNode
        var files: Int
        var skipped: Int
        var denied: Bool
    }

    private func assemble(_ id: Int) -> Built? {
        guard id >= 0 && id < slots.count, let slot = slots[id] else { return nil }
        slots[id] = nil

        switch slot {
        case .ready(let node, let files, let skipped):
            return Built(node: node, files: files, skipped: skipped, denied: false)

        case .pending(let pending):
            if pending.denied {
                return Built(
                    node: FileNode(
                        id: makeNodeID(workerSlot: 255, sequence: &assembleSeq),
                        name: pending.name,
                        isDirectory: true,
                        byteSize: 0,
                        category: .other,
                        fileID: pending.identity
                    ),
                    files: 0,
                    skipped: max(pending.skipped, 1),
                    denied: true
                )
            }

            var children = pending.fileNodes
            children.reserveCapacity(pending.fileNodes.count + pending.childIDs.count + pending.mounts.count)
            var totalBytes = pending.fileBytes
            var totalMix = pending.fileMix
            var totalFiles = pending.fileCount
            var totalSkipped = pending.skipped

            for childID in pending.childIDs {
                guard let child = assemble(childID) else { continue }
                totalSkipped += child.skipped
                if child.denied { continue }
                children.append(child.node)
                totalBytes += child.node.byteSize
                totalMix.add(child.node.categoryMix)
                totalFiles += child.files
            }
            if !pending.mounts.isEmpty {
                children.append(contentsOf: pending.mounts)
            }

            sortChildren(&children)
            let node = FileNode(
                id: makeNodeID(workerSlot: 255, sequence: &assembleSeq),
                name: pending.name,
                isDirectory: true,
                byteSize: totalBytes,
                category: totalMix.dominantCategory,
                children: children,
                mix: totalMix,
                fileCount: totalFiles,
                fileID: pending.identity
            )
            for child in children {
                child.parent = node
            }
            return Built(node: node, files: totalFiles, skipped: totalSkipped, denied: false)
        }
    }

    private func identity(of fd: Int32) -> FileIdentity? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return FileIdentity(info)
    }
}

private let vnodeDirectory: UInt32 = 2

private func path(of fd: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
    let end = buffer.firstIndex(of: 0) ?? buffer.count
    let bytes = buffer.prefix(end).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}
