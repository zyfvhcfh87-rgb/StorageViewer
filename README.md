# StorageViewer

A fast, native macOS disk space analyzer built with Swift and SwiftUI. StorageViewer scans folders and volumes in parallel and visualizes storage usage with an interactive treemap and synchronized largest-items list.

![StorageViewer Screenshot](storageviewer-v1.png)

## Features

- **Fast Parallel Scanner** — Uses low-level `openat` and `getattrlistbulk` across worker threads for rapid scans without following symlinks or crossing volume boundaries.
- **Interactive Treemap** — Squarified treemap with rectangles proportional to logical byte size, color-coded by file category, smooth hover highlights, and click-to-zoom with breadcrumb navigation.
- **Synchronized List & Map** — Selection stays in sync between the treemap and the largest-children list, showing both parent and total percentages.
- **Instant Name Filter** — Filter files and folders live across the current view (`⌘F`).
- **Built-in File Management** — Open items, reveal in Finder, copy, paste, duplicate, rename, or move to Trash directly from the context menu (mount points are kept read-only for safety).
- **Zero External Dependencies** — Pure Swift 6 + SwiftUI + AppKit with no third-party packages.

## Requirements

- **macOS 14.0 (Sonoma)** or later
- **Swift 6.0+** (Xcode 16+ or Xcode Command Line Tools) to build from source

## Installation

### Build from Source (Recommended)

```bash
git clone https://github.com/zyfvhcfh87-rgb/StorageViewer.git
cd StorageViewer
./scripts/build-app.sh
```

This runs the test suite, builds a release binary, and packages `StorageViewer.app` in the repository root. You can then drag `StorageViewer.app` into `/Applications` or launch it directly:

```bash
open StorageViewer.app
```

### Prebuilt Releases (Gatekeeper Note)

If you download a prebuilt `.app` or archive from [GitHub Releases](https://github.com/zyfvhcfh87-rgb/StorageViewer/releases), it is ad-hoc signed rather than notarized with a paid Apple Developer ID. On first launch, macOS Gatekeeper may block it. To allow it once:

1. Open **System Settings → Privacy & Security** and click **Open Anyway**, **or**
2. Run in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/StorageViewer.app
   ```

## Usage & Shortcuts

StorageViewer is not sandboxed and reads folders with your normal user permissions — **Full Disk Access is not required**.

| Action | Shortcut |
| --- | --- |
| Choose Folder… | `⌘O` |
| Rescan | `⌘R` |
| Filter Names | `⌘F` |
| Back | `⌘[` |
| Forward | `⌘]` |
| Enclosing Folder | `⌘↑` |
| Cancel Scan | `⌘.` |
| Clear Filter / Go Up | `Esc` |

## Project Structure

```text
├── Package.swift                  # SwiftPM manifest (Swift 6, macOS 14+)
├── Sources/
│   ├── StorageViewerCore/         # Scanner, FileNode, TreemapLayout, TreeEditor, NameFilter, HoverWave
│   └── StorageViewer/             # SwiftUI/AppKit app shell, TreemapView, LargestListView, DialScanView
├── Tests/
│   └── StorageViewerTests/        # Unit tests for scanner, layout, history, hover wave, and tree editor
├── packaging/                     # Info.plist and AppIcon.icns
└── scripts/
    └── build-app.sh               # Test, release build, bundle, and ad-hoc codesign script
```

## Development

```bash
# Run the test suite
swift test

# Run in debug mode
swift run

# Build the release .app bundle
./scripts/build-app.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on opening issues and pull requests.

## License

StorageViewer is licensed under the [MIT License](LICENSE).
