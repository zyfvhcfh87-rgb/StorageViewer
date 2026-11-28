# Contributing to StorageViewer

Thanks for your interest in contributing to **StorageViewer**!

## Getting Started

1. Fork the repository and clone your fork:
   ```bash
   git clone https://github.com/<your-username>/StorageViewer.git
   cd StorageViewer
   ```
2. Verify that the test suite passes on macOS 14+ with Swift 6+:
   ```bash
   swift test
   ```
3. Build and launch the app bundle locally:
   ```bash
   ./scripts/build-app.sh
   open StorageViewer.app
   ```

## Guidelines

- **Keep dependencies minimal:** StorageViewer intentionally uses only Apple system frameworks (SwiftUI, AppKit, Foundation, Darwin).
- **Keep core logic testable:** Place filesystem scanning, layout math, filtering, and tree-editing logic in `StorageViewerCore` and cover changes with unit tests in `Tests/StorageViewerTests/`.
- **Verify before opening a PR:** Run `swift test` and `./scripts/build-app.sh` to confirm tests pass and the release build succeeds cleanly.
- **Focused PRs:** Keep pull requests scoped to a single fix or feature with a clear description of what changed and why.

## Reporting Bugs & Suggesting Features

Please use the GitHub issue templates for [bug reports](.github/ISSUE_TEMPLATE/bug_report.md) and [feature requests](.github/ISSUE_TEMPLATE/feature_request.md).
