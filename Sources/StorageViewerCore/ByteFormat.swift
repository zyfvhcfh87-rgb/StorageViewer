import Foundation

public enum ByteFormat {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    public static func bytes(_ value: Int64) -> String {
        let negative = value < 0
        var magnitude: Double
        if value == Int64.min {
            magnitude = Double(Int64.max) + 1
        } else {
            magnitude = Double(negative ? -value : value)
        }
        var unit = 0
        while magnitude >= 1024, unit < units.count - 1 {
            magnitude /= 1024
            unit += 1
        }
        let number: String
        if unit == 0 {
            number = formatGroupedInt(Int64(magnitude))
        } else if magnitude >= 100 {
            number = formatFixed(magnitude, digits: 0)
        } else if magnitude >= 10 {
            number = formatFixed(magnitude, digits: 1)
        } else {
            number = formatFixed(magnitude, digits: 2)
        }
        return (negative ? "-" : "") + number + " " + units[unit]
    }

    public static func count(_ value: Int) -> String {
        formatGroupedInt(Int64(value))
    }

    /// One decimal, with a floor so tiny shares do not display as zero.
    public static func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0, part > 0 else { return "0%" }
        let value = (Double(part) / Double(whole)) * 100
        if value < 0.1 { return "<0.1%" }
        return formatFixed(value, digits: 1) + "%"
    }

    /// Lock-free en_US grouped decimal formatting (e.g. 8421 -> "8,421").
    private static func formatGroupedInt(_ value: Int64) -> String {
        if value == 0 { return "0" }
        let negative = value < 0
        var n: UInt64 = negative ? (0 &- UInt64(bitPattern: value)) : UInt64(value)
        if n < 1000 {
            return negative ? "-\(n)" : "\(n)"
        }
        var buf: [UInt8] = []
        buf.reserveCapacity(27)
        var group = 0
        while n > 0 {
            if group == 3 {
                buf.append(0x2C) // ','
                group = 0
            }
            buf.append(UInt8(48 + (n % 10)))
            n /= 10
            group += 1
        }
        if negative {
            buf.append(0x2D) // '-'
        }
        buf.reverse()
        return String(decoding: buf, as: UTF8.self)
    }

    /// Lock-free fixed-decimal formatting without grouping separator (matches en_US NumberFormatter).
    private static func formatFixed(_ value: Double, digits: Int) -> String {
        switch digits {
        case 0:
            let rounded = Int64(value.rounded(.toNearestOrEven))
            return "\(rounded)"
        case 1:
            let scaled = Int64((value * 10.0).rounded(.toNearestOrEven))
            let whole = scaled / 10
            let frac = abs(scaled % 10)
            return "\(whole).\(frac)"
        case 2:
            let scaled = Int64((value * 100.0).rounded(.toNearestOrEven))
            let whole = scaled / 100
            let frac = abs(scaled % 100)
            if frac < 10 {
                return "\(whole).0\(frac)"
            }
            return "\(whole).\(frac)"
        default:
            return String(format: "%.\(digits)f", value)
        }
    }
}
