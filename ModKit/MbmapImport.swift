import Foundation

// Reads an mbmap v2 register map (https://github.com/nobrega8/mbmap-library)
// into watches. A watch shows an unsigned 16-bit register (with a divisor), a
// bit or a Float32, so only registers that can be shown exactly that way are
// imported; the others are named in `skipped`.

struct MbmapImportResult {
    var items: [WatchItem] = []
    var skipped: [String] = []
}

enum MbmapImportError: LocalizedError {
    case notJSON
    case notMbmap
    case unsupportedVersion(Int)
    case noRegisters

    var errorDescription: String? {
        switch self {
        case .notJSON:                    return "The file is not valid JSON."
        case .notMbmap:                   return "The file is not an mbmap register map."
        case .unsupportedVersion(let v):  return "mbmap version \(v) is not supported; only version 2 is read."
        case .noRegisters:                return "The map has no \"registers\" list."
        }
    }
}

enum MbmapImport {

    static func watches(from data: Data) throws -> MbmapImportResult {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw MbmapImportError.notJSON
        }
        guard let version = root["mbmap"] as? Int else { throw MbmapImportError.notMbmap }
        guard version == 2 else { throw MbmapImportError.unsupportedVersion(version) }
        guard let registers = root["registers"] as? [[String: Any]] else { throw MbmapImportError.noRegisters }

        let base = (root["address_base"] as? Int) == 1 ? 1 : 0
        let fileByteLittle = (root["byte_order"] as? String) == "little"
        let fileWordLittle = (root["word_order"] as? String) == "little"

        var result = MbmapImportResult()
        var seen = Set<UInt16>()

        for reg in registers {
            let name = (reg["name"] as? String) ?? ""
            let label = name.isEmpty ? "(unnamed)" : name

            guard (reg["area"] as? String) == "holding" else {
                result.skipped.append("\(label): not a holding register")
                continue
            }
            guard let rawAddress = integer(reg["address"]), (0...0xFFFF).contains(rawAddress - base) else {
                result.skipped.append("\(label): address out of range")
                continue
            }
            let address = UInt16(rawAddress - base)
            let scale = (reg["scale"] as? Double) ?? 1.0
            let offset = (reg["offset"] as? Double) ?? 0.0
            let type = (reg["type"] as? String) ?? "uint16"
            let byteLittle = reg["byte_order"].map { ($0 as? String) == "little" } ?? fileByteLittle
            let wordLittle = reg["word_order"].map { ($0 as? String) == "little" } ?? fileWordLittle

            let watchType: WatchType
            var divisor = 1.0

            if reg["bits"] != nil || reg["parts"] != nil || reg["scale_factor"] != nil {
                result.skipped.append("\(label): bit field, parts or scale_factor")
                continue
            }
            if offset != 0 {
                result.skipped.append("\(label): has an offset")
                continue
            }
            switch type {
            case "bool":
                guard let bit = integer(reg["bit"]), (0...15).contains(bit) else {
                    result.skipped.append("\(label): bool without a bit")
                    continue
                }
                watchType = .bit(bit)
            case "uint16":
                guard let d = divisorFor(scale: scale), !byteLittle else {
                    result.skipped.append("\(label): scale \(scale) or byte order not shown by a watch")
                    continue
                }
                divisor = d
                watchType = .register
            case "float32":
                guard scale == 1.0, !byteLittle else {
                    result.skipped.append("\(label): scaled or little-byte float32")
                    continue
                }
                watchType = .float32(wordLittle ? .cdab : .abcd)
            default:
                result.skipped.append("\(label): type \(type) is not shown by a watch")
                continue
            }

            // A bit watch may share its register with other bits; anything else needs its own address.
            if case .bit = watchType {} else if !seen.insert(address).inserted {
                result.skipped.append("\(label): address already used by an earlier register")
                continue
            }
            result.items.append(WatchItem(name: name.isEmpty ? "Register \(address)" : name,
                                          address: address, type: watchType, divisor: divisor))
        }
        return result
    }

    /// The divisor that reproduces `scale` (1/n for an integer n), or nil.
    static func divisorFor(scale: Double) -> Double? {
        guard scale > 0, scale.isFinite else { return nil }
        if scale == 1.0 { return 1.0 }
        let n = (1.0 / scale).rounded()
        guard n >= 1, abs(1.0 / n - scale) < 1e-12 else { return nil }
        return n
    }

    /// An integer written as a JSON number, a decimal string or a 0x string.
    private static func integer(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let s = value as? String {
            if s.lowercased().hasPrefix("0x") { return Int(s.dropFirst(2), radix: 16) }
            return Int(s)
        }
        return nil
    }
}
