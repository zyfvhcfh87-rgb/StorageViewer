import AppKit
import CoreGraphics
import StorageViewerCore
import SwiftUI

struct TreemapView: View {
    var folder: FileNode
    var selection: UUID?
    var brightIDs: Set<UUID>?
    var onSelect: (FileNode) -> Void
    var onZoom: (FileNode) -> Void
    var onHover: (FileNode?) -> Void
    var revision: Int = 0
    var contextMenu: (FileNode) -> NSMenu = { _ in NSMenu() }

    @State private var settled: FileNode?
    @State private var flight: Flight?
    @State private var flightEndTask: Task<Void, Never>?
    @State private var layouts = LayoutMemo()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(paused: flight == nil)) { _ in
                let progress = currentProgress()
                let snapshot = picture(in: geo.size, progress: progress)
                ZStack {
                    TreemapBaseCanvas(snapshot: snapshot, selection: selection)
                    TreemapHoverOverlay(snapshot: snapshot, selection: selection)
                    if folder.byteSize == 0, snapshot.siblingOpacity < 0.2 {
                        Text(folder.children.isEmpty ? "This folder is empty." : "These items are 0 bytes.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondary)
                            .opacity(Double(1 - snapshot.siblingOpacity))
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture().onEnded { event in
                        guard let node = hit(event.location, in: snapshot) else { return }
                        if node.isDirectory {
                            onZoom(node)
                        } else {
                            onSelect(node)
                        }
                    }
                )
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        onHover(hit(location, in: snapshot))
                    case .ended:
                        onHover(nil)
                    }
                }
                .background(
                    TreemapMenuCatcher { [snapshot] point in
                        hit(point, in: snapshot)
                    } menu: { node in
                        contextMenu(node)
                    }
                )
            }
            .accessibilityIdentifier("treemap")
            .accessibilityLabel("Map of \(folder.name)")
        }
        .onAppear {
            if settled == nil { settled = folder }
        }
        .onChange(of: folder.id) { _, _ in
            beginFlight(to: folder)
        }
        .onDisappear {
            flightEndTask?.cancel()
            flightEndTask = nil
        }
    }

    private func currentProgress() -> CGFloat {
        guard let flight else { return 1 }
        let raw = min(1, max(0, (CACurrentMediaTime() - flight.startTime) / Flight.duration))
        let eased = 1 - pow(1 - raw, 3)
        return CGFloat(eased)
    }

    private func beginFlight(to destination: FileNode) {
        flightEndTask?.cancel()
        flightEndTask = nil
        let origin = flight?.to ?? settled ?? destination
        guard origin.id != destination.id else {
            settled = destination
            flight = nil
            return
        }
        let mode = ZoomMode.between(origin, destination)
        let target = destination.id
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) {
            flight = Flight(from: origin, to: destination, mode: mode, startTime: CACurrentMediaTime())
        }
        flightEndTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int((Flight.duration * 1000).rounded()) + 16))
            guard !Task.isCancelled, flight?.to.id == target else { return }
            settled = destination
            flight = nil
        }
    }

    private func picture(in size: CGSize, progress: CGFloat) -> TreemapPicture {
        let canvas = CGRect(origin: .zero, size: size)
        guard size.width > 1, size.height > 1 else {
            return TreemapPicture(siblings: [], children: [], plate: nil, plateOpacity: 0, siblingOpacity: 0, childOpacity: 1)
        }
        guard let flight else {
            return finish(TreemapPicture(
                siblings: [],
                children: blocks(folder.children, owner: folder.id, in: canvas),
                plate: nil,
                plateOpacity: 0,
                siblingOpacity: 0,
                childOpacity: 1
            ), bright: brightIDs)
        }
        let t = min(1, max(0, progress))
        switch flight.mode {
        case .crossfade:
            return finish(TreemapPicture(
                siblings: blocks(flight.from.children, owner: flight.from.id, in: canvas),
                children: blocks(flight.to.children, owner: flight.to.id, in: canvas),
                plate: nil,
                plateOpacity: 0,
                siblingOpacity: 1 - t,
                childOpacity: t
            ), bright: brightIDs)
        case .zoomIn:
            return finish(zoomPicture(parent: flight.from, child: flight.to, t: t, canvas: canvas), bright: brightIDs)
        case .zoomOut:
            return finish(zoomPicture(parent: flight.to, child: flight.from, t: 1 - t, canvas: canvas), bright: brightIDs)
        }
    }

    private func finish(_ shot: TreemapPicture, bright: Set<UUID>?) -> TreemapPicture {
        var shot = shot
        shot.bright = bright
        return shot
    }

    private func zoomPicture(parent: FileNode, child: FileNode, t: CGFloat, canvas: CGRect) -> TreemapPicture {
        let parentBlocks = blocks(parent.children, owner: parent.id, in: canvas)
        guard let focus = parentBlocks.first(where: { $0.node.id == child.id })?.rect else {
            return TreemapPicture(
                siblings: parentBlocks,
                children: blocks(child.children, owner: child.id, in: canvas),
                plate: nil,
                plateOpacity: 0,
                siblingOpacity: 1 - t,
                childOpacity: t
            )
        }
        let siblings = parentBlocks.filter { $0.node.id != child.id }
        let nested = blocks(child.children, owner: child.id, in: canvas).map { block in
            var moved = block
            moved.rect = mapIntoFocus(block.rect, focus: focus, canvas: canvas.size, t: t)
            return moved
        }
        let plate = lerpRect(focus, canvas, t)
        let childOpacity = fadeIn(t)
        return TreemapPicture(
            siblings: siblings,
            children: nested,
            plate: plate,
            plateColor: Theme.color(for: child.category),
            plateOpacity: Double(1 - t),
            siblingOpacity: 1 - t,
            childOpacity: childOpacity
        )
    }

    private func blocks(_ nodes: [FileNode], owner: UUID, in canvas: CGRect) -> [PlacedBlock] {
        layouts.blocks(owner: owner, size: canvas.size, revision: revision) {
            let placed = TreemapLayout.layoutNodes(nodes, in: canvas)
            var blocks: [PlacedBlock] = []
            blocks.reserveCapacity(min(placed.count, 512))
            for item in placed {
                let rect = item.rect
                // Skip sub-pixel slivers that cannot be painted or clicked.
                guard rect.width > 0.4, rect.height > 0.4 else { continue }
                let pad = paddedRect(rect)
                let needsLabel = pad.width > 44 && pad.height > 14
                blocks.append(PlacedBlock(
                    node: item.node,
                    rect: rect,
                    tone: BlockTone(node: item.node),
                    measure: needsLabel ? LabelMeasure(node: item.node) : nil
                ))
            }
            return blocks
        }
    }

    private func hit(_ point: CGPoint, in picture: TreemapPicture) -> FileNode? {
        if picture.childOpacity > 0.35, let node = picture.children.last(where: { $0.rect.contains(point) })?.node {
            return node
        }
        if picture.siblingOpacity > 0.35, let node = picture.siblings.last(where: { $0.rect.contains(point) })?.node {
            return node
        }
        return picture.children.last(where: { $0.rect.contains(point) })?.node
    }
}

/// Renders all blocks, GPU-tiled patterns, selection border, and labels.
/// Does NOT read hover state so mouse movement never triggers a full map repaint.
private struct TreemapBaseCanvas: View {
    var snapshot: TreemapPicture
    var selection: UUID?

    var body: some View {
        Canvas { context, _ in
            draw(snapshot, selection: selection, in: context)
        }
    }

    private func draw(_ picture: TreemapPicture, selection: UUID?, in context: GraphicsContext) {
        for block in picture.siblings {
            fill(block, opacity: picture.siblingOpacity, bright: picture.bright, in: context)
        }
        if let plate = picture.plate, picture.plateOpacity > 0.01, let color = picture.plateColor {
            let rect = paddedRect(plate)
            let path = Path(roundedRect: rect, cornerRadius: min(2, rect.height / 2))
            context.fill(path, with: .color(color.opacity(picture.plateOpacity)))
        }
        for block in picture.children {
            fill(block, opacity: picture.childOpacity, bright: picture.bright, in: context)
        }
        if picture.siblingOpacity > 0.4 {
            for block in picture.siblings {
                strokeSelectionAndLabel(block, opacity: picture.siblingOpacity, bright: picture.bright, selection: selection, in: context)
            }
        }
        if picture.childOpacity > 0.72 {
            for block in picture.children {
                strokeSelectionAndLabel(block, opacity: picture.childOpacity, bright: picture.bright, selection: selection, in: context)
            }
        }
    }

    private func fill(_ block: PlacedBlock, opacity: CGFloat, bright: Set<UUID>?, in context: GraphicsContext) {
        let rect = paddedRect(block.rect)
        guard rect.width > 0.4, rect.height > 0.4, opacity > 0.01 else { return }
        let isDimmed = dimmed(block.node, bright: bright)
        let strength = (isDimmed ? 0.16 : 1) * opacity
        let path = Path(rect)
        context.fill(path, with: .color(Theme.color(for: block.node.category).opacity(strength)))

        if !isDimmed, rect.width > 16, rect.height > 16, opacity > 0.4 {
            let tile = PatternTileBank.tile(for: block.tone.grain.pattern, light: block.tone.lightMark)
            let origin = CGPoint(
                x: rect.minX + block.tone.grain.phaseX,
                y: rect.minY + block.tone.grain.phaseY
            )
            if opacity >= 0.999 {
                context.fill(path, with: .tiledImage(tile, origin: origin))
            } else {
                var patternContext = context
                patternContext.opacity = Double(opacity)
                patternContext.fill(path, with: .tiledImage(tile, origin: origin))
            }
        }
    }

    private func strokeSelectionAndLabel(
        _ block: PlacedBlock,
        opacity: CGFloat,
        bright: Set<UUID>?,
        selection: UUID?,
        in context: GraphicsContext
    ) {
        let rect = paddedRect(block.rect)
        guard rect.width > 2, rect.height > 2 else { return }
        let isDimmed = dimmed(block.node, bright: bright)
        let selected = block.node.id == selection
        if selected {
            context.stroke(
                Path(rect.insetBy(dx: 1, dy: 1)),
                with: .color(Theme.selection.opacity(opacity)),
                lineWidth: 2
            )
        }
        guard !isDimmed, rect.width > 44, rect.height > 14, opacity > 0.8 else { return }
        let measure = block.measure ?? LabelMeasure(node: block.node)
        var clipped = context
        clipped.clip(to: Path(rect.insetBy(dx: 2, dy: 1)))
        let ink = (selected ? Theme.onSelection : Theme.text).opacity(opacity)
        let showsSize = rect.height > 28 && rect.width > 72
        if let plate = labelPlate(in: rect, measure: measure, showsSize: showsSize) {
            paintLabelBacking(selected: selected, plate: plate, opacity: opacity, on: &clipped)
        }
        clipped.draw(
            Text(block.node.name).font(.system(size: 10, weight: .medium)).foregroundColor(ink),
            at: CGPoint(x: rect.minX + 5, y: rect.minY + 9),
            anchor: .leading
        )
        if showsSize {
            clipped.draw(
                Text(measure.sizeText).font(.system(size: 10)).foregroundColor(ink.opacity(0.78)),
                at: CGPoint(x: rect.minX + 5, y: rect.minY + 21),
                anchor: .leading
            )
        }
    }
}

/// Ultra-lightweight overlay that draws only the single 1px hover border.
private struct TreemapHoverOverlay: View {
    @Environment(ScanSession.self) private var session
    var snapshot: TreemapPicture
    var selection: UUID?

    var body: some View {
        let hoveredID = session.hoveredID
        Canvas { context, _ in
            guard let hoveredID, hoveredID != selection else { return }
            if snapshot.childOpacity > 0.72,
               let block = snapshot.children.first(where: { $0.node.id == hoveredID }) {
                strokeHover(block, opacity: snapshot.childOpacity, bright: snapshot.bright, in: context)
                return
            }
            if snapshot.siblingOpacity > 0.4,
               let block = snapshot.siblings.first(where: { $0.node.id == hoveredID }) {
                strokeHover(block, opacity: snapshot.siblingOpacity, bright: snapshot.bright, in: context)
            }
        }
        .allowsHitTesting(false)
    }

    private func strokeHover(_ block: PlacedBlock, opacity: CGFloat, bright: Set<UUID>?, in context: GraphicsContext) {
        let rect = paddedRect(block.rect)
        guard rect.width > 2, rect.height > 2, !dimmed(block.node, bright: bright) else { return }
        context.stroke(
            Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1),
            with: .color(Theme.text.opacity(0.45 * opacity)),
            lineWidth: 1
        )
    }
}

@inline(__always)
private func dimmed(_ node: FileNode, bright: Set<UUID>?) -> Bool {
    guard let bright else { return false }
    return !bright.contains(node.id)
}

@inline(__always)
private func paddedRect(_ rect: CGRect) -> CGRect {
    let inset: CGFloat = rect.width > 12 && rect.height > 12 ? 2 : (rect.width > 5 && rect.height > 5 ? 1 : 0)
    guard inset > 0 else { return rect }
    return rect.insetBy(dx: inset, dy: inset)
}

/// Pre-rendered 2x Retina repeating GPU tiles for all 15 block patterns (light + dark).
/// Built once on first use (< 50 KB total), replacing thousands of per-frame CPU vector paths.
@MainActor
private enum PatternTileBank {
    private static let scale: CGFloat = 2.0
    private static let darkTiles: [BlockPattern: Image] = buildTiles(light: false)
    private static let lightTiles: [BlockPattern: Image] = buildTiles(light: true)

    static func tile(for pattern: BlockPattern, light: Bool) -> Image {
        let bank = light ? lightTiles : darkTiles
        return bank[pattern] ?? Image(systemName: "square")
    }

    private static func buildTiles(light: Bool) -> [BlockPattern: Image] {
        var result: [BlockPattern: Image] = [:]
        for pattern in BlockPattern.allCases {
            if let cg = renderTile(pattern, light: light) {
                result[pattern] = Image(decorative: cg, scale: scale)
            }
        }
        return result
    }

    private static func tileSize(for pattern: BlockPattern) -> CGSize {
        switch pattern {
        case .dots: CGSize(width: 8, height: 8)
        case .obliqueDashes: CGSize(width: 11, height: 11)
        case .horizontalDashes: CGSize(width: 11, height: 15)
        case .verticalDashes: CGSize(width: 15, height: 11)
        case .waves: CGSize(width: 13, height: 8)
        case .squares: CGSize(width: 10, height: 10)
        case .bubbles: CGSize(width: 14, height: 14)
        case .crosshatch: CGSize(width: 8, height: 8)
        case .rings: CGSize(width: 13, height: 13)
        case .diagonalGrid: CGSize(width: 13, height: 13)
        case .stipple: CGSize(width: 47, height: 47)
        case .chevrons: CGSize(width: 11, height: 11)
        case .triangles: CGSize(width: 12, height: 12)
        case .plusSigns: CGSize(width: 11, height: 11)
        case .brokenRings: CGSize(width: 12, height: 12)
        }
    }

    private static func renderTile(_ pattern: BlockPattern, light: Bool) -> CGImage? {
        let size = tileSize(for: pattern)
        let pixelW = max(1, Int((size.width * scale).rounded()))
        let pixelH = max(1, Int((size.height * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Match SwiftUI top-left coordinate space at 2x Retina scale.
        ctx.scaleBy(x: CGFloat(pixelW) / size.width, y: CGFloat(pixelH) / size.height)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.miter)

        let rgb: CGFloat = light ? 1.0 : 0.0
        let alpha = CGFloat(BlockPattern.markOpacity)
        ctx.setFillColor(red: rgb, green: rgb, blue: rgb, alpha: alpha)
        ctx.setStrokeColor(red: rgb, green: rgb, blue: rgb, alpha: alpha)

        let cx = size.width / 2
        let cy = size.height / 2

        switch pattern {
        case .dots:
            fillDisk(ctx, x: cx, y: cy, diameter: 2.4)

        case .obliqueDashes:
            strokeLine(ctx, x1: cx - 3.1, y1: cy - 3.1, x2: cx + 3.1, y2: cy + 3.1, width: 1.2)

        case .horizontalDashes:
            strokeLine(ctx, x1: cx - 3.3, y1: 3.75, x2: cx + 3.3, y2: 3.75, width: 1.2)
            strokeLine(ctx, x1: cx - 3.3, y1: 11.25, x2: cx + 3.3, y2: 11.25, width: 1.2)

        case .verticalDashes:
            strokeLine(ctx, x1: 3.75, y1: cy - 3.3, x2: 3.75, y2: cy + 3.3, width: 1.2)
            strokeLine(ctx, x1: 11.25, y1: cy - 3.3, x2: 11.25, y2: cy + 3.3, width: 1.2)

        case .waves:
            let wavelength: CGFloat = 13
            let amplitude: CGFloat = 2.2
            ctx.setLineWidth(1.05)
            ctx.beginPath()
            var x: CGFloat = -2
            var first = true
            while x <= wavelength + 2.01 {
                let theta = (x / wavelength) * (2 * .pi)
                let y = cy + sin(theta) * amplitude
                if first {
                    ctx.move(to: CGPoint(x: x, y: y))
                    first = false
                } else {
                    ctx.addLine(to: CGPoint(x: x, y: y))
                }
                x += 0.5
            }
            ctx.strokePath()

        case .squares:
            let side: CGFloat = 5.4
            ctx.setLineWidth(1.1)
            ctx.stroke(CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side))

        case .bubbles:
            strokeRing(ctx, x: cx, y: cy, diameter: 8.2, width: 1.15)

        case .crosshatch:
            let s = size.width
            strokeLine(ctx, x1: -s, y1: 0, x2: s, y2: 2 * s, width: 0.8)
            strokeLine(ctx, x1: 0, y1: 0, x2: s, y2: s, width: 0.8)
            strokeLine(ctx, x1: 0, y1: -s, x2: 2 * s, y2: s, width: 0.8)
            strokeLine(ctx, x1: s, y1: 0, x2: 0, y2: s, width: 0.8)
            strokeLine(ctx, x1: 2 * s, y1: 0, x2: 0, y2: 2 * s, width: 0.8)
            strokeLine(ctx, x1: s, y1: -s, x2: -s, y2: s, width: 0.8)

        case .rings:
            strokeRing(ctx, x: cx, y: cy, diameter: 7.2, width: 1.05)
            strokeRing(ctx, x: cx, y: cy, diameter: 2.8, width: 0.95)

        case .diagonalGrid:
            let reach: CGFloat = 3.7
            ctx.setLineWidth(1.1)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx, y: cy - reach))
            ctx.addLine(to: CGPoint(x: cx + reach, y: cy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + reach))
            ctx.addLine(to: CGPoint(x: cx - reach, y: cy))
            ctx.closePath()
            ctx.strokePath()

        case .stipple:
            let step: CGFloat = 4.7
            let cells = 10
            for row in 0..<cells {
                for column in 0..<cells {
                    var mix = UInt32(bitPattern: Int32(truncatingIfNeeded: column &* 1_664_525 &+ row &* 2_265_843 &+ 1_013_904_223))
                    mix ^= mix >> 16
                    mix = mix &* 2_246_822_519
                    if mix % 5 == 0 { continue }
                    let jx = CGFloat(Int(mix % 5)) - 2
                    let jy = CGFloat(Int((mix >> 8) % 5)) - 2
                    let diameter: CGFloat = mix % 3 == 0 ? 0.95 : 1.35
                    let px = (CGFloat(column) + 0.5) * step + jx * 0.55
                    let py = (CGFloat(row) + 0.5) * step + jy * 0.55
                    fillDisk(ctx, x: px, y: py, diameter: diameter)
                }
            }

        case .chevrons:
            let arm: CGFloat = 3.3
            ctx.setLineWidth(1.2)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx - arm * 0.45, y: cy - arm))
            ctx.addLine(to: CGPoint(x: cx + arm * 0.72, y: cy))
            ctx.addLine(to: CGPoint(x: cx - arm * 0.45, y: cy + arm))
            ctx.strokePath()

        case .triangles:
            let height: CGFloat = 4.2
            ctx.setLineWidth(1.1)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: cx, y: cy - height * 0.72))
            ctx.addLine(to: CGPoint(x: cx + height * 0.9, y: cy + height * 0.58))
            ctx.addLine(to: CGPoint(x: cx - height * 0.9, y: cy + height * 0.58))
            ctx.closePath()
            ctx.strokePath()

        case .plusSigns:
            let arm: CGFloat = 2.8
            strokeLine(ctx, x1: cx - arm, y1: cy, x2: cx + arm, y2: cy, width: 1.2)
            strokeLine(ctx, x1: cx, y1: cy - arm, x2: cx, y2: cy + arm, width: 1.2)

        case .brokenRings:
            ctx.setLineWidth(1.2)
            ctx.beginPath()
            ctx.addArc(
                center: CGPoint(x: cx, y: cy),
                radius: 3.4,
                startAngle: .pi * 0.35,
                endAngle: .pi * 1.7,
                clockwise: false
            )
            ctx.strokePath()
        }

        return ctx.makeImage()
    }

    private static func fillDisk(_ ctx: CGContext, x: CGFloat, y: CGFloat, diameter: CGFloat) {
        ctx.fillEllipse(in: CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter))
    }

    private static func strokeRing(_ ctx: CGContext, x: CGFloat, y: CGFloat, diameter: CGFloat, width: CGFloat) {
        ctx.setLineWidth(width)
        ctx.strokeEllipse(in: CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter))
    }

    private static func strokeLine(_ ctx: CGContext, x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat, width: CGFloat) {
        ctx.setLineWidth(width)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: x1, y: y1))
        ctx.addLine(to: CGPoint(x: x2, y: y2))
        ctx.strokePath()
    }
}

/// Type color for one block, plus a mask taken from the name.
/// The color hash is unchanged. The mask does not use the node id, so a rescan keeps it.
private struct BlockTone {
    var grain: BlockGrain
    var lightMark: Bool

    init(node: FileNode) {
        grain = BlockGrain.forName(node.name)
        lightMark = node.category == .other
    }
}

private struct Flight {
    var from: FileNode
    var to: FileNode
    var mode: ZoomMode
    var startTime: CFTimeInterval

    static let duration: CFTimeInterval = 0.48
}

private enum ZoomMode {
    case zoomIn
    case zoomOut
    case crossfade

    static func between(_ from: FileNode, _ to: FileNode) -> ZoomMode {
        if from.children.contains(where: { $0.id == to.id }) { return .zoomIn }
        if to.children.contains(where: { $0.id == from.id }) { return .zoomOut }
        return .crossfade
    }
}

private struct LayoutKey: Hashable {
    var revision: Int
    var owner: UUID
    var width: Int
    var height: Int
}

private final class LayoutMemo {
    private var stored: [LayoutKey: [PlacedBlock]] = [:]

    func blocks(owner: UUID, size: CGSize, revision: Int, make: () -> [PlacedBlock]) -> [PlacedBlock] {
        let key = LayoutKey(
            revision: revision,
            owner: owner,
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded())
        )
        if let hit = stored[key] { return hit }
        let made = make()
        if stored.count > 6 { stored.removeAll(keepingCapacity: true) }
        stored[key] = made
        return made
    }
}

private struct PlacedBlock {
    var node: FileNode
    var rect: CGRect
    var tone: BlockTone
    /// Computed lazily only for blocks large enough to display a text label.
    var measure: LabelMeasure?
}

@MainActor
private struct LabelMeasure {
    private static let nameAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10, weight: .medium)
    ]
    private static let sizeAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10)
    ]

    var nameWidth: CGFloat
    var nameHeight: CGFloat
    var sizeWidth: CGFloat
    var sizeHeight: CGFloat
    var sizeText: String

    init(node: FileNode) {
        let nameBox = (node.name as NSString).size(withAttributes: Self.nameAttributes)
        nameWidth = nameBox.width
        nameHeight = min(max(nameBox.height, 11), 16)
        sizeText = ByteFormat.bytes(node.byteSize)
        let sizeBox = (sizeText as NSString).size(withAttributes: Self.sizeAttributes)
        sizeWidth = sizeBox.width
        sizeHeight = min(max(sizeBox.height, 11), 16)
    }
}

private struct TreemapPicture {
    var siblings: [PlacedBlock]
    var children: [PlacedBlock]
    var plate: CGRect?
    var plateColor: Color?
    var plateOpacity: Double
    var siblingOpacity: CGFloat
    var childOpacity: CGFloat
    var bright: Set<UUID>?

    init(
        siblings: [PlacedBlock],
        children: [PlacedBlock],
        plate: CGRect?,
        plateColor: Color? = nil,
        plateOpacity: Double,
        siblingOpacity: CGFloat,
        childOpacity: CGFloat
    ) {
        self.siblings = siblings
        self.children = children
        self.plate = plate
        self.plateColor = plateColor
        self.plateOpacity = plateOpacity
        self.siblingOpacity = siblingOpacity
        self.childOpacity = childOpacity
        self.bright = nil
    }
}

private func mapIntoFocus(_ rect: CGRect, focus: CGRect, canvas: CGSize, t: CGFloat) -> CGRect {
    let startScale = min(focus.width / canvas.width, focus.height / canvas.height)
    let startX = focus.midX - canvas.width * startScale / 2
    let startY = focus.midY - canvas.height * startScale / 2
    let scale = lerp(startScale, 1, t)
    let originX = lerp(startX, 0, t)
    let originY = lerp(startY, 0, t)
    return CGRect(
        x: originX + rect.minX * scale,
        y: originY + rect.minY * scale,
        width: rect.width * scale,
        height: rect.height * scale
    )
}

private func lerpRect(_ from: CGRect, _ to: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(
        x: lerp(from.minX, to.minX, t),
        y: lerp(from.minY, to.minY, t),
        width: lerp(from.width, to.width, t),
        height: lerp(from.height, to.height, t)
    )
}

private func lerp(_ from: CGFloat, _ to: CGFloat, _ t: CGFloat) -> CGFloat {
    from + (to - from) * t
}

private func fadeIn(_ t: CGFloat) -> CGFloat {
    let x = min(1, max(0, (t - 0.05) / 0.5))
    return x * x * (3 - 2 * x)
}

/// Plate tight around the name, and the size when that second line is shown.
/// Same thresholds as the label itself: a block that skips the label never gets a plate.
private func labelPlate(in rect: CGRect, measure: LabelMeasure, showsSize: Bool) -> CGRect? {
    guard measure.nameWidth > 0.5 else { return nil }
    var textWidth = measure.nameWidth
    let top = rect.minY + 9 - measure.nameHeight / 2
    var bottom = rect.minY + 9 + measure.nameHeight / 2
    if showsSize {
        textWidth = max(textWidth, measure.sizeWidth)
        bottom = max(bottom, rect.minY + 21 + measure.sizeHeight / 2)
    }
    let padX: CGFloat = 4
    let padY: CGFloat = 2.5
    let plate = CGRect(
        x: rect.minX + 5 - padX,
        y: top - padY,
        width: textWidth + padX * 2,
        height: bottom - top + padY * 2
    )
    let fitted = plate.intersection(rect.insetBy(dx: 2, dy: 1))
    guard !fitted.isNull, !fitted.isInfinite, fitted.width > 3, fitted.height > 3 else { return nil }
    return fitted
}

/// Solid plate behind the words so the mask stops at the letters.
/// Amber only when this block is the selection. The rest of the block keeps its mask.
private func paintLabelBacking(selected: Bool, plate: CGRect, opacity: CGFloat, on layer: inout GraphicsContext) {
    let color = selected ? Theme.selection : Theme.labelInk
    layer.fill(Path(plate), with: .color(color.opacity(opacity)))
}
