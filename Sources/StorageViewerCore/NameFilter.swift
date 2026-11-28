import Foundation

public enum NameFilter {
    public struct Row: @unchecked Sendable {
        public var node: FileNode
        public var depth: Int
        public var parentSize: Int64

        public init(node: FileNode, depth: Int, parentSize: Int64) {
            self.node = node
            self.depth = depth
            self.parentSize = parentSize
        }
    }

    public struct SearchResult: @unchecked Sendable {
        public var rows: [Row]
        public var matchedTopCount: Int
        public var brightIDs: Set<UUID>
        public var hasMore: Bool

        public init(rows: [Row], matchedTopCount: Int, brightIDs: Set<UUID>, hasMore: Bool) {
            self.rows = rows
            self.matchedTopCount = matchedTopCount
            self.brightIDs = brightIDs
            self.hasMore = hasMore
        }
    }

    /// Pre-parsed query so trimming and ASCII lowering happen once per search, not per file.
    private struct PreparedQuery {
        let trimmed: String
        let asciiLower: [UInt8]
        let isASCII: Bool
        let isEmpty: Bool

        init(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            self.trimmed = t
            self.isEmpty = t.isEmpty
            var bytes: [UInt8] = []
            var ascii = true
            bytes.reserveCapacity(t.utf8.count)
            for b in t.utf8 {
                if b >= 0x80 {
                    ascii = false
                    break
                }
                bytes.append((b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b)
            }
            self.asciiLower = ascii ? bytes : []
            self.isASCII = ascii
        }

        @inline(__always)
        func matches(_ name: String) -> Bool {
            if isEmpty { return true }
            if isASCII {
                var mutableName = name
                let fast: Bool? = mutableName.withUTF8 { haystack in
                    containsASCIIFolded(haystack: haystack, needle: asciiLower)
                }
                if let fast { return fast }
            }
            return name.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// Returns `nil` if `haystack` contains any non-ASCII byte (caller falls back to Unicode diacritic matching).
    @inline(__always)
    private static func containsASCIIFolded(haystack: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> Bool? {
        let hCount = haystack.count
        let nCount = needle.count
        if nCount == 0 { return true }

        // First verify pure ASCII and fast-reject if haystack is shorter than needle.
        // Note: a shorter UTF-8 string could still match if non-ASCII normalization applied,
        // so check ASCII on every byte before returning false.
        if hCount < nCount {
            for i in 0..<hCount {
                if haystack[i] >= 0x80 { return nil }
            }
            return false
        }

        let first = needle[0]
        let limit = hCount - nCount
        var i = 0
        while i <= limit {
            let raw = haystack[i]
            if raw >= 0x80 { return nil }
            let low = (raw >= 0x41 && raw <= 0x5A) ? (raw &+ 32) : raw
            if low == first {
                var matched = true
                var j = 1
                while j < nCount {
                    let hr = haystack[i + j]
                    if hr >= 0x80 { return nil }
                    let hl = (hr >= 0x41 && hr <= 0x5A) ? (hr &+ 32) : hr
                    if hl != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return true }
            }
            i += 1
        }
        // Check remaining tail bytes for non-ASCII so accented characters near the end fall back properly.
        while i < hCount {
            if haystack[i] >= 0x80 { return nil }
            i += 1
        }
        return false
    }

    public static func matches(name: String, query: String) -> Bool {
        PreparedQuery(query).matches(name)
    }

    /// Rows for the list. An empty query follows `expanded`. A query keeps a folder when any nested name matches, and shows that chain even if the folder is collapsed.
    public static func listedRows(
        children: [FileNode],
        expanded: Set<UUID>,
        query: String,
        parentSize: Int64
    ) -> [Row] {
        let prepared = PreparedQuery(query)
        if prepared.isEmpty {
            return expandedRows(children: children, expanded: expanded, parentSize: parentSize)
        }
        return search(children: children, query: prepared.trimmed, parentSize: parentSize, rowLimit: nil).rows
    }

    /// Builds rows for the normal (unfiltered) tree following `expanded`.
    public static func expandedRows(
        children: [FileNode],
        expanded: Set<UUID>,
        parentSize: Int64
    ) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(children.count)
        func walk(_ nodes: [FileNode], depth: Int, parentSize: Int64) {
            for node in nodes {
                rows.append(Row(node: node, depth: depth, parentSize: parentSize))
                guard node.isDirectory, expanded.contains(node.id) else { continue }
                walk(node.children, depth: depth + 1, parentSize: node.byteSize)
            }
        }
        walk(children, depth: 0, parentSize: parentSize)
        return rows
    }

    /// Single-pass search producing both capped rows for the list and bright IDs for the map.
    /// Supports early cancellation and optional row capping (keeping largest matches first).
    public static func search(
        children: [FileNode],
        query: String,
        parentSize: Int64,
        rowLimit: Int?,
        isCancelled: () -> Bool = { false }
    ) -> SearchResult {
        let prepared = PreparedQuery(query)
        guard !prepared.isEmpty else {
            return SearchResult(rows: [], matchedTopCount: children.count, brightIDs: [], hasMore: false)
        }

        var ids = Set<UUID>()
        var steps = 0
        var aborted = false

        func markHits(_ node: FileNode) -> Bool {
            if aborted { return false }
            steps &+= 1
            if (steps & 4095) == 0, isCancelled() {
                aborted = true
                return false
            }
            var hit = prepared.matches(node.name)
            if node.isDirectory {
                for child in node.children {
                    if markHits(child) {
                        hit = true
                    }
                    if aborted { return false }
                }
            }
            if hit { ids.insert(node.id) }
            return hit
        }

        var matchedTopCount = 0
        for node in children {
            if markHits(node) {
                matchedTopCount += 1
            }
            if aborted {
                return SearchResult(rows: [], matchedTopCount: 0, brightIDs: [], hasMore: false)
            }
        }

        var rows: [Row] = []
        if let rowLimit {
            rows.reserveCapacity(min(rowLimit, ids.count))
        } else {
            rows.reserveCapacity(ids.count)
        }
        var hasMore = false

        func collect(_ nodes: [FileNode], depth: Int, parentSize: Int64) {
            for node in nodes where ids.contains(node.id) {
                if let rowLimit, rows.count >= rowLimit {
                    hasMore = true
                    return
                }
                rows.append(Row(node: node, depth: depth, parentSize: parentSize))
                if node.isDirectory {
                    collect(node.children, depth: depth + 1, parentSize: node.byteSize)
                    if hasMore { return }
                }
            }
        }
        collect(children, depth: 0, parentSize: parentSize)

        return SearchResult(
            rows: rows,
            matchedTopCount: matchedTopCount,
            brightIDs: ids,
            hasMore: hasMore
        )
    }

    /// The node itself, or a nested name, matches `query`. One walk.
    public static func hits(in nodes: [FileNode], query: String) -> Set<UUID> {
        let prepared = PreparedQuery(query)
        var ids = Set<UUID>()
        func walk(_ node: FileNode) -> Bool {
            var hit = prepared.matches(node.name)
            if node.isDirectory {
                for child in node.children where walk(child) {
                    hit = true
                }
            }
            if hit { ids.insert(node.id) }
            return hit
        }
        for node in nodes {
            _ = walk(node)
        }
        return ids
    }
}
