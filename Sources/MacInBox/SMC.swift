import Foundation
import IOKit

/// Read-only access to the System Management Controller (temperatures and fans).
/// The request layout and data types follow exelban/stats (MIT, © 2019 Serhiy Mytrovtsiy).
/// Writing keys, and therefore fan control, is intentionally left out: it needs a root helper.
final class SMC {
    // Matches the 80-byte structure expected by the AppleSMC user client.
    private struct Request {
        struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0, release: UInt16 = 0 }
        struct Limit { var version: UInt16 = 0, length: UInt16 = 0, cpu: UInt32 = 0, gpu: UInt32 = 0, memory: UInt32 = 0 }
        struct KeyInfo { var size: UInt32 = 0, type: UInt32 = 0, attributes: UInt8 = 0 }
        var key: UInt32 = 0
        var version = Version()
        var limit = Limit()
        var info = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var index: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }

    private enum Command { static let read: UInt8 = 5, keyAtIndex: UInt8 = 8, keyInfo: UInt8 = 9 }

    private var connection: io_connect_t = 0
    private var infos: [UInt32: Request.KeyInfo] = [:]

    init?() {
        guard MemoryLayout<Request>.stride == 80 else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else { return nil }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    func value(_ name: String) -> Double? {
        let key = Self.code(name)
        guard let info = info(for: key) else { return nil }
        var request = Request()
        request.key = key
        request.info.size = info.size
        request.command = Command.read
        guard let answer = call(request) else { return nil }
        let bytes = withUnsafeBytes(of: answer.bytes) { Array($0.prefix(Int(info.size))) }
        return Self.decode(bytes, type: Self.name(info.type))
    }

    func allKeys() -> [String] {
        guard let count = value("#KEY"), count > 0, count < 100_000 else { return [] }
        return (0..<UInt32(count)).compactMap { index in
            var request = Request()
            request.command = Command.keyAtIndex
            request.index = index
            return call(request).map { Self.name($0.key) }
        }
    }

    static func decode(_ bytes: [UInt8], type: String) -> Double? {
        func bigEndian(_ count: Int) -> UInt32? {
            bytes.count >= count ? bytes.prefix(count).reduce(0) { $0 << 8 | UInt32($1) } : nil
        }
        switch type {
        case "ui8 ": return bigEndian(1).map(Double.init)
        case "ui16": return bigEndian(2).map(Double.init)
        case "ui32": return bigEndian(4).map(Double.init)
        case "fpe2": return bigEndian(2).map { Double($0) / 4 }
        case "sp78": return bigEndian(2).map { Double(Int16(bitPattern: UInt16($0))) / 256 }
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let bits = bytes.prefix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        default: return nil
        }
    }

    private func info(for key: UInt32) -> Request.KeyInfo? {
        if let known = infos[key] { return known }
        var request = Request()
        request.key = key
        request.command = Command.keyInfo
        guard let info = call(request)?.info, (1...32).contains(info.size) else { return nil }
        infos[key] = info
        return info
    }

    private func call(_ request: Request) -> Request? {
        var input = request
        var output = Request()
        var size = MemoryLayout<Request>.stride
        // Selector 2 is the SMC kernel entry point. A non-zero result means the key was rejected.
        guard IOConnectCallStructMethod(connection, 2, &input, size, &output, &size) == kIOReturnSuccess,
              output.result == 0 else { return nil }
        return output
    }

    private static func code(_ name: String) -> UInt32 {
        name.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func name(_ code: UInt32) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }
}
