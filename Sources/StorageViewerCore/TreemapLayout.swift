import CoreGraphics
import Foundation

public struct TreemapItem: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var rect: CGRect

    public init(id: UUID, rect: CGRect) {
        self.id = id
        self.rect = rect
    }
}

public enum TreemapLayout {
    /// Squarified treemap. Rectangle area is proportional to `size`.
    /// Zero-size entries are omitted. The layout fills `bounds`.
    public static func layout(entries: [(id: UUID, size: Int64)], in bounds: CGRect) -> [TreemapItem] {
        guard bounds.width > 0, bounds.height > 0, !entries.isEmpty else { return [] }

        var usable: [(id: UUID, size: Int64)] = []
        usable.reserveCapacity(entries.count)
        var total: Int64 = 0
        var alreadySorted = true
        var prevSize = Int64.max
        var prevID: UUID?

        for entry in entries where entry.size > 0 {
            if entry.size > prevSize || (entry.size == prevSize && prevID.map({ compareUUID(entry.id, $0) }) == true) {
                alreadySorted = false
            }
            prevSize = entry.size
            prevID = entry.id
            usable.append(entry)
            total += entry.size
        }

        guard !usable.isEmpty, total > 0 else { return [] }

        if !alreadySorted {
            usable.sort { lhs, rhs in
                if lhs.size != rhs.size { return lhs.size > rhs.size }
                return compareUUID(lhs.id, rhs.id)
            }
        }

        let areaScale = (Double(bounds.width) * Double(bounds.height)) / Double(total)
        let count = usable.count
        var weights = [Double]()
        weights.reserveCapacity(count)
        for entry in usable {
            weights.append(Double(entry.size) * areaScale)
        }

        var result: [TreemapItem] = []
        result.reserveCapacity(count)

        var x = Double(bounds.minX)
        var y = Double(bounds.minY)
        var dx = Double(bounds.width)
        var dy = Double(bounds.height)
        var start = 0

        while start < count {
            let remaining = count - start
            if remaining == 1 || dx <= 0.000_001 || dy <= 0.000_001 {
                let tailSum = sumRange(weights, start..<count)
                appendPlaced(
                    usable: usable,
                    weights: weights,
                    range: start..<count,
                    sum: tailSum,
                    x: x,
                    y: y,
                    dx: max(dx, 0),
                    dy: max(dy, 0),
                    into: &result
                )
                break
            }

            let side = min(dx, dy)
            let sideSquared = side * side
            let first = weights[start]
            var rowSum = first
            var rowMin = first
            var best = worstRatio(sum: rowSum, maxWeight: first, minWeight: rowMin, sideSquared: sideSquared)
            var rowEnd = start + 1

            while rowEnd < count {
                let nextWeight = weights[rowEnd]
                let candidateSum = rowSum + nextWeight
                let candidateMin = nextWeight
                let candidate = worstRatio(
                    sum: candidateSum,
                    maxWeight: first,
                    minWeight: candidateMin,
                    sideSquared: sideSquared
                )
                if candidate <= best {
                    best = candidate
                    rowSum = candidateSum
                    rowMin = candidateMin
                    rowEnd += 1
                } else {
                    break
                }
            }

            appendPlaced(
                usable: usable,
                weights: weights,
                range: start..<rowEnd,
                sum: rowSum,
                x: x,
                y: y,
                dx: dx,
                dy: dy,
                into: &result
            )

            if dx >= dy {
                let stripWidth = dy > 0 ? rowSum / dy : 0
                x += stripWidth
                dx -= stripWidth
            } else {
                let stripHeight = dx > 0 ? rowSum / dx : 0
                y += stripHeight
                dy -= stripHeight
            }
            start = rowEnd
        }

        return result
    }

    public static func layout(nodes: [FileNode], in bounds: CGRect) -> [TreemapItem] {
        layoutNodes(nodes, in: bounds).map { TreemapItem(id: $0.node.id, rect: $0.rect) }
    }

    /// Direct node-preserving squarified layout. Avoids rebuilding a UUID lookup dictionary in the renderer.
    public static func layoutNodes(_ nodes: [FileNode], in bounds: CGRect) -> [(node: FileNode, rect: CGRect)] {
        guard bounds.width > 0, bounds.height > 0, !nodes.isEmpty else { return [] }

        var usable: [FileNode] = []
        usable.reserveCapacity(nodes.count)
        var total: Int64 = 0
        var alreadySorted = true
        var prevSize = Int64.max
        var prevID: UUID?

        for node in nodes where node.byteSize > 0 {
            if node.byteSize > prevSize || (node.byteSize == prevSize && prevID.map({ compareUUID(node.id, $0) }) == true) {
                alreadySorted = false
            }
            prevSize = node.byteSize
            prevID = node.id
            usable.append(node)
            total += node.byteSize
        }

        guard !usable.isEmpty, total > 0 else { return [] }

        if !alreadySorted {
            usable.sort { lhs, rhs in
                if lhs.byteSize != rhs.byteSize { return lhs.byteSize > rhs.byteSize }
                return compareUUID(lhs.id, rhs.id)
            }
        }

        let areaScale = (Double(bounds.width) * Double(bounds.height)) / Double(total)
        let count = usable.count
        var weights: [Double] = []
        weights.reserveCapacity(count)
        for node in usable {
            weights.append(Double(node.byteSize) * areaScale)
        }

        var result: [(node: FileNode, rect: CGRect)] = []
        result.reserveCapacity(count)

        var x = Double(bounds.minX)
        var y = Double(bounds.minY)
        var dx = Double(bounds.width)
        var dy = Double(bounds.height)
        var start = 0

        while start < count {
            let remaining = count - start
            if remaining == 1 || dx <= 0.000_001 || dy <= 0.000_001 {
                let tailSum = sumRange(weights, start..<count)
                appendPlacedNodes(
                    usable: usable,
                    weights: weights,
                    range: start..<count,
                    sum: tailSum,
                    x: x,
                    y: y,
                    dx: max(dx, 0),
                    dy: max(dy, 0),
                    into: &result
                )
                break
            }

            let side = min(dx, dy)
            let sideSquared = side * side
            let first = weights[start]
            var rowSum = first
            var best = worstRatio(sum: rowSum, maxWeight: first, minWeight: first, sideSquared: sideSquared)
            var rowEnd = start + 1

            while rowEnd < count {
                let nextWeight = weights[rowEnd]
                let candidateSum = rowSum + nextWeight
                let candidate = worstRatio(
                    sum: candidateSum,
                    maxWeight: first,
                    minWeight: nextWeight,
                    sideSquared: sideSquared
                )
                if candidate <= best {
                    best = candidate
                    rowSum = candidateSum
                    rowEnd += 1
                } else {
                    break
                }
            }

            appendPlacedNodes(
                usable: usable,
                weights: weights,
                range: start..<rowEnd,
                sum: rowSum,
                x: x,
                y: y,
                dx: dx,
                dy: dy,
                into: &result
            )

            if dx >= dy {
                let stripWidth = dy > 0 ? rowSum / dy : 0
                x += stripWidth
                dx -= stripWidth
            } else {
                let stripHeight = dx > 0 ? rowSum / dx : 0
                y += stripHeight
                dy -= stripHeight
            }
            start = rowEnd
        }

        return result
    }

    private static func appendPlacedNodes(
        usable: [FileNode],
        weights: [Double],
        range: Range<Int>,
        sum: Double,
        x: Double,
        y: Double,
        dx: Double,
        dy: Double,
        into result: inout [(node: FileNode, rect: CGRect)]
    ) {
        guard sum > 0, dx > 0, dy > 0 else { return }
        if dx >= dy {
            let width = max(0, sum / dy)
            var cursorY = y
            for i in range {
                let height = width > 0 ? max(0, weights[i] / width) : 0
                result.append((usable[i], CGRect(x: x, y: cursorY, width: width, height: height)))
                cursorY += height
            }
        } else {
            let height = max(0, sum / dx)
            var cursorX = x
            for i in range {
                let width = height > 0 ? max(0, weights[i] / height) : 0
                result.append((usable[i], CGRect(x: cursorX, y: y, width: width, height: height)))
                cursorX += width
            }
        }
    }

    /// Exact O(1) worst aspect ratio for a sorted descending row along `side`.
    @inline(__always)
    private static func worstRatio(sum: Double, maxWeight: Double, minWeight: Double, sideSquared: Double) -> Double {
        guard sum > 0, minWeight > 0, sideSquared > 0 else { return .infinity }
        let sumSquared = sum * sum
        let a = (sideSquared * maxWeight) / sumSquared
        let b = sumSquared / (sideSquared * minWeight)
        return max(a, b)
    }

    @inline(__always)
    private static func sumRange(_ weights: [Double], _ range: Range<Int>) -> Double {
        var total = 0.0
        for i in range {
            total += weights[i]
        }
        return total
    }

    private static func appendPlaced(
        usable: [(id: UUID, size: Int64)],
        weights: [Double],
        range: Range<Int>,
        sum: Double,
        x: Double,
        y: Double,
        dx: Double,
        dy: Double,
        into result: inout [TreemapItem]
    ) {
        guard sum > 0, dx > 0, dy > 0 else { return }
        if dx >= dy {
            let width = max(0, sum / dy)
            var cursorY = y
            for i in range {
                let height = width > 0 ? max(0, weights[i] / width) : 0
                result.append(TreemapItem(
                    id: usable[i].id,
                    rect: CGRect(x: x, y: cursorY, width: width, height: height)
                ))
                cursorY += height
            }
        } else {
            let height = max(0, sum / dx)
            var cursorX = x
            for i in range {
                let width = height > 0 ? max(0, weights[i] / height) : 0
                result.append(TreemapItem(
                    id: usable[i].id,
                    rect: CGRect(x: cursorX, y: y, width: width, height: height)
                ))
                cursorX += width
            }
        }
    }

    /// Allocation-free lexicographical comparison matching `lhs.uuidString < rhs.uuidString`.
    @inline(__always)
    private static func compareUUID(_ lhs: UUID, _ rhs: UUID) -> Bool {
        let a = lhs.uuid
        let b = rhs.uuid
        if a.0 != b.0 { return a.0 < b.0 }
        if a.1 != b.1 { return a.1 < b.1 }
        if a.2 != b.2 { return a.2 < b.2 }
        if a.3 != b.3 { return a.3 < b.3 }
        if a.4 != b.4 { return a.4 < b.4 }
        if a.5 != b.5 { return a.5 < b.5 }
        if a.6 != b.6 { return a.6 < b.6 }
        if a.7 != b.7 { return a.7 < b.7 }
        if a.8 != b.8 { return a.8 < b.8 }
        if a.9 != b.9 { return a.9 < b.9 }
        if a.10 != b.10 { return a.10 < b.10 }
        if a.11 != b.11 { return a.11 < b.11 }
        if a.12 != b.12 { return a.12 < b.12 }
        if a.13 != b.13 { return a.13 < b.13 }
        if a.14 != b.14 { return a.14 < b.14 }
        return a.15 < b.15
    }
}
