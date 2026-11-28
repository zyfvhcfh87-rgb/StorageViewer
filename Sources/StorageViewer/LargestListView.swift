import StorageViewerCore
import SwiftUI

enum ListRowID: Hashable {
    case node(UUID)
    case empty(UUID)
}

struct ListDisplayRow: Identifiable {
    enum Kind {
        case node(FileNode)
        case empty(UUID)
    }

    var kind: Kind
    var depth: Int
    var parentSize: Int64

    var id: ListRowID {
        switch kind {
        case .node(let node): .node(node.id)
        case .empty(let parent): .empty(parent)
        }
    }
}

struct LargestListView: View {
    var rows: [ListDisplayRow]
    var headerCountText: String
    var isEmptyFolder: Bool
    var expanded: Set<UUID>
    var rootSize: Int64
    var selection: UUID?
    var scrollToken: Int
    var hasMore: Bool
    var isFiltering: Bool
    var onSelect: (FileNode) -> Void
    var onToggle: (FileNode) -> Void
    var onShowMore: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Contents")
                Spacer()
                if isFiltering {
                    Text("Filtering…")
                } else {
                    Text(headerCountText)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
            .padding(.horizontal, 10)
            .frame(height: 28)

            Rectangle().fill(Theme.border).frame(height: 1)

            header
                .padding(.horizontal, 10)
                .frame(height: 22)

            Rectangle().fill(Theme.border).frame(height: 1)

            if rows.isEmpty {
                Text(isEmptyFolder ? "This folder is empty." : (isFiltering ? "Searching…" : "No matching names."))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                rowView(row)
                                    .id(row.id)
                            }
                            if hasMore {
                                HStack(spacing: 8) {
                                    Text("Showing largest \(ByteFormat.count(rows.count)) matches")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Theme.secondary)
                                    Spacer()
                                    Button("Show more") { onShowMore() }
                                        .buttonStyle(QuietButtonStyle())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                            }
                        }
                        .padding(.bottom, 8)
                    }
                    .onChange(of: scrollToken) { _, _ in
                        guard let selection else { return }
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(ListRowID.node(selection), anchor: .top)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("largest-list")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Size")
                .frame(width: 72, alignment: .trailing)
                .help("Logical size")
            Text("Folder")
                .frame(width: 58, alignment: .trailing)
                .help("Percent of the enclosing folder")
            Text("Root")
                .frame(width: 52, alignment: .trailing)
                .help("Percent of the scanned folder")
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.secondary)
    }

    @ViewBuilder
    private func rowView(_ row: ListDisplayRow) -> some View {
        switch row.kind {
        case .empty:
            Text("Empty")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 28 + CGFloat(row.depth) * 14)
                .frame(height: 26)
        case .node(let node):
            FileRowView(
                node: node,
                depth: row.depth,
                parentSize: row.parentSize,
                rootSize: rootSize,
                selected: selection == node.id,
                isOpen: node.isDirectory && expanded.contains(node.id),
                onSelect: onSelect,
                onToggle: onToggle
            )
        }
    }
}

/// Isolated row view so hovering one row only updates that row, never rebuilding the list.
private struct FileRowView: View {
    var node: FileNode
    var depth: Int
    var parentSize: Int64
    var rootSize: Int64
    var selected: Bool
    var isOpen: Bool
    var onSelect: (FileNode) -> Void
    var onToggle: (FileNode) -> Void

    @State private var isHovered = false

    var body: some View {
        let sizeText = ByteFormat.bytes(node.byteSize)
        let folderShare = ByteFormat.percent(node.byteSize, of: parentSize)
        let rootShare = ByteFormat.percent(node.byteSize, of: rootSize)
        HStack(spacing: 6) {
            Color.clear.frame(width: CGFloat(depth) * 14)
            Circle()
                .fill(selected ? Theme.onSelection : Theme.color(for: node.category))
                .frame(width: 7, height: 7)
            Text(node.name)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Theme.onSelection : Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if node.isDirectory {
                Button {
                    onToggle(node)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(selected ? Theme.onSelection : (isOpen ? Theme.text : Theme.secondary))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 18, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "Collapse \(node.name)" : "Expand \(node.name)")
                .help(isOpen ? "Collapse" : "Show contents")
            } else {
                Color.clear.frame(width: 18, height: 22)
            }
            Text(sizeText)
                .font(.system(size: 12))
                .foregroundStyle(selected ? Theme.onSelection : Theme.text)
                .monospacedDigit()
                .frame(width: 72, alignment: .trailing)
            Text(folderShare)
                .font(.system(size: 12))
                .foregroundStyle(selected ? Theme.onSelection : Theme.secondary)
                .monospacedDigit()
                .frame(width: 58, alignment: .trailing)
            Text(rootShare)
                .font(.system(size: 12))
                .foregroundStyle(selected ? Theme.onSelection : Theme.secondary)
                .monospacedDigit()
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: 26)
        .background(selected ? Theme.selection : (isHovered ? Color.white.opacity(0.04) : Color.clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { onSelect(node) }
        }
        .contextMenu { ItemMenu(node: node) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(node.name), \(sizeText), \(folderShare) of folder, \(rootShare) of root")
    }
}
