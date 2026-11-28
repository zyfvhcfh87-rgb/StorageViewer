import Foundation

public enum FileCategory: String, CaseIterable, Sendable {
    case code
    case images
    case video
    case audio
    case archives
    case documents
    case other

    public var displayName: String {
        switch self {
        case .code: "Code"
        case .images: "Images"
        case .video: "Video"
        case .audio: "Audio"
        case .archives: "Archives"
        case .documents: "Documents"
        case .other: "Other"
        }
    }

    public static func classify(name: String) -> FileCategory {
        var copy = name
        if let fast = copy.withUTF8({ classifyUTF8($0) }) {
            return fast
        }
        let ext = fastExtension(name)
        if ext.isEmpty {
            return exactNameMap[asciiLowercased(name[...])] ?? .other
        }
        return extensionMap[ext] ?? .other
    }

    /// Zero-allocation UTF-8 classification for ASCII extensions and exact code filenames.
    public static func classifyUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> FileCategory? {
        let count = bytes.count
        guard count > 0 else { return .other }

        var dot = count - 1
        while dot > 0 && bytes[dot] != 0x2E {
            dot -= 1
        }

        if dot == 0 || bytes[dot] != 0x2E {
            guard count >= 7 && count <= 14 else { return .other }
            return classifyExactNameUTF8(bytes)
        }

        let extStart = dot + 1
        let extLen = count - extStart
        guard extLen > 0 else { return .other }

        if extLen <= 8 {
            var key: UInt64 = 0
            for i in extStart..<count {
                let b = bytes[i]
                if b >= 0x80 { return nil }
                let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                key = (key << 8) | UInt64(lower)
            }
            return shortExtensionTable[key] ?? .other
        }

        if extLen == 9 && asciiEqualsLower(bytes, start: extStart, expected: "gitignore") {
            return .code
        }
        if extLen == 12 && asciiEqualsLower(bytes, start: extStart, expected: "editorconfig") {
            return .code
        }
        if extLen == 13 && asciiEqualsLower(bytes, start: extStart, expected: "gitattributes") {
            return .code
        }
        return .other
    }

    private static func classifyExactNameUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> FileCategory {
        switch bytes.count {
        case 7:
            if asciiEqualsLower(bytes, start: 0, expected: "gemfile")
                || asciiEqualsLower(bytes, start: 0, expected: "podfile") {
                return .code
            }
        case 8:
            if asciiEqualsLower(bytes, start: 0, expected: "makefile")
                || asciiEqualsLower(bytes, start: 0, expected: "rakefile") {
                return .code
            }
        case 10:
            if asciiEqualsLower(bytes, start: 0, expected: "dockerfile")
                || asciiEqualsLower(bytes, start: 0, expected: ".gitignore") {
                return .code
            }
        case 13:
            if asciiEqualsLower(bytes, start: 0, expected: "containerfile")
                || asciiEqualsLower(bytes, start: 0, expected: ".editorconfig") {
                return .code
            }
        case 14:
            if asciiEqualsLower(bytes, start: 0, expected: ".gitattributes") {
                return .code
            }
        default:
            break
        }
        return .other
    }

    private static func asciiEqualsLower(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, expected: StaticString) -> Bool {
        let len = expected.utf8CodeUnitCount
        guard start + len == bytes.count else { return false }
        return expected.withUTF8Buffer { exp in
            for i in 0..<len {
                let b = bytes[start + i]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                if lower != exp[i] { return false }
            }
            return true
        }
    }

    private static func packASCII(_ ext: String) -> UInt64 {
        var key: UInt64 = 0
        for b in ext.utf8 {
            key = (key << 8) | UInt64(b)
        }
        return key
    }

    private static let shortExtensionTable: [UInt64: FileCategory] = {
        var table: [UInt64: FileCategory] = [:]
        table.reserveCapacity(extensionMap.count)
        for (ext, cat) in extensionMap where ext.utf8.count <= 8 {
            table[packASCII(ext)] = cat
        }
        return table
    }()

    /// Extracts and lowercases the path extension without Objective-C bridging.
    private static func fastExtension(_ name: String) -> String {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: 0x2E), dot != utf8.startIndex else { return "" }
        let extStart = utf8.index(after: dot)
        guard extStart < utf8.endIndex else { return "" }
        return asciiLowercased(name[extStart...])
    }

    /// Fast ASCII lowercasing that avoids ICU overhead for the common case.
    private static func asciiLowercased(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        var hasUppercase = false
        for byte in utf8 {
            if byte >= 0x80 {
                return slice.lowercased()
            }
            if byte >= 0x41 && byte <= 0x5A {
                hasUppercase = true
            }
        }
        if !hasUppercase {
            return String(slice)
        }
        return String(unsafeUninitializedCapacity: utf8.count) { buffer in
            var index = 0
            for byte in utf8 {
                buffer[index] = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
                index += 1
            }
            return index
        }
    }

    private static let exactNameMap: [String: FileCategory] = [
        "makefile": .code,
        "dockerfile": .code,
        "containerfile": .code,
        "gemfile": .code,
        "rakefile": .code,
        "podfile": .code,
        ".gitignore": .code,
        ".gitattributes": .code,
        ".editorconfig": .code
    ]

    private static let extensionMap: [String: FileCategory] = {
        var map: [String: FileCategory] = [:]
        map.reserveCapacity(140)
        let groups: [(FileCategory, [String])] = [
            (.code, [
                "swift", "m", "mm", "h", "hh", "c", "cc", "cpp", "cxx", "hpp", "hxx",
                "rs", "py", "pyi", "rb", "php", "java", "kt", "kts", "scala", "go",
                "cs", "fs", "hs", "ml", "erl", "ex", "exs", "clj", "lua", "pl", "r",
                "js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte",
                "html", "htm", "css", "scss", "sass", "less",
                "json", "xml", "yml", "yaml", "toml", "ini", "plist",
                "sh", "bash", "zsh", "fish", "sql", "gradle", "cmake",
                "lock", "mod", "sum", "gitignore", "gitattributes", "editorconfig"
            ]),
            (.images, [
                "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff",
                "bmp", "ico", "icns", "svg", "raw", "dng", "psd", "ai", "eps"
            ]),
            (.video, [
                "mp4", "mov", "m4v", "mkv", "avi", "webm", "wmv", "flv", "mpg", "mpeg"
            ]),
            (.audio, [
                "mp3", "wav", "aac", "flac", "m4a", "aiff", "aif", "ogg", "opus", "wma"
            ]),
            (.archives, [
                "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar", "dmg", "iso", "pkg"
            ]),
            (.documents, [
                "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                "pages", "numbers", "key", "txt", "rtf", "md", "csv",
                "epub", "odt", "ods", "odp"
            ])
        ]
        for (category, extensions) in groups {
            for ext in extensions {
                map[ext] = category
            }
        }
        return map
    }()
}
