import Foundation

public enum FileCategory: String, CaseIterable, Sendable {
    case code
    case images
    case video
    case audio
    case archives
    case documents
    case other

    public static func classify(name: String) -> FileCategory {
        var name = name
        if let result = name.withUTF8({ classifyUTF8($0) }) {
            return result
        }
        return classifyUTF8Slow(name)
    }

    /// Fast zero-allocation classification directly from raw UTF-8 filename bytes.
    public static func classifyUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> FileCategory? {
        let count = bytes.count
        guard count > 0 else { return .other }

        // Find the last '.' byte (0x2E).
        var dot = count - 1
        while dot > 0 && bytes[dot] != 0x2E {
            dot -= 1
        }

        if dot == 0 || bytes[dot] != 0x2E {
            // No extension (or hidden file like ".bashrc" with dot only at index 0).
            guard count >= 7 && count <= 13 else { return .other }
            return classifyExtensionlessUTF8(bytes)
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

    private static func classifyUTF8Slow(_ name: String) -> FileCategory {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            switch name.lowercased() {
            case "makefile", "dockerfile", "containerfile", "gemfile", "rakefile", "podfile":
                return .code
            default:
                return .other
            }
        }
        let extStart = name.index(after: dot)
        guard extStart < name.endIndex else { return .other }
        let ext = name[extStart...].lowercased()
        return fallbackExtensions[ext] ?? .other
    }

    private static func classifyExtensionlessUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> FileCategory {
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
            if asciiEqualsLower(bytes, start: 0, expected: "dockerfile") {
                return .code
            }
        case 13:
            if asciiEqualsLower(bytes, start: 0, expected: "containerfile") {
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
        table.reserveCapacity(fallbackExtensions.count)
        for (ext, cat) in fallbackExtensions where ext.utf8.count <= 8 {
            table[packASCII(ext)] = cat
        }
        return table
    }()

    private static let fallbackExtensions: [String: FileCategory] = {
        var map: [String: FileCategory] = [:]
        for ext in [
            "swift", "m", "mm", "h", "hh", "c", "cc", "cpp", "cxx", "hpp", "hxx",
            "rs", "py", "pyi", "rb", "php", "java", "kt", "kts", "scala", "go",
            "cs", "fs", "hs", "ml", "erl", "ex", "exs", "clj", "lua", "pl", "r",
            "js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte",
            "html", "htm", "css", "scss", "sass", "less",
            "json", "xml", "yml", "yaml", "toml", "ini", "plist",
            "sh", "bash", "zsh", "fish", "sql", "gradle", "cmake",
            "lock", "mod", "sum", "gitignore", "gitattributes", "editorconfig"
        ] {
            map[ext] = .code
        }
        for ext in [
            "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff",
            "bmp", "ico", "icns", "svg", "raw", "dng", "psd", "ai", "eps"
        ] {
            map[ext] = .images
        }
        for ext in [
            "mp4", "mov", "m4v", "mkv", "avi", "webm", "wmv", "flv", "mpg", "mpeg"
        ] {
            map[ext] = .video
        }
        for ext in [
            "mp3", "wav", "aac", "flac", "m4a", "aiff", "aif", "ogg", "opus", "wma"
        ] {
            map[ext] = .audio
        }
        for ext in [
            "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar", "dmg", "iso", "pkg"
        ] {
            map[ext] = .archives
        }
        for ext in [
            "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
            "pages", "numbers", "key", "txt", "rtf", "md", "csv",
            "epub", "odt", "ods", "odp"
        ] {
            map[ext] = .documents
        }
        return map
    }()
}
