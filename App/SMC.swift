import Foundation
import IOKit

/// The System Management Controller: temperatures, power and fans on Apple silicon. The app only reads it; writing
/// (fan control) lives in the fan helper alone (FanHelper/), which runs as root. Reading needs no administrator’s password.
final class SMC {
    struct Key: Equatable { let code: UInt32; let name: String; let size: UInt32; let type: UInt32 }

    /// The driver's call, as its C struct lays it out (80 bytes): Swift would pack a field into the key info's tail
    /// padding, so it is spelled out.
    struct Message {
        struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
        struct Limits { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, memory: UInt32 = 0 }
        struct Info { var size: UInt32 = 0; var type: UInt32 = 0; var attributes: UInt8 = 0; var padding: (UInt8, UInt8, UInt8) = (0, 0, 0) }
        var key: UInt32 = 0
        var version = Version()
        var limits = Limits()
        var info = Info()
        var result: UInt8 = 0, status: UInt8 = 0, command: UInt8 = 0
        var index: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }

    enum Command: UInt8 { case read = 5, write = 6, keyAtIndex = 8, info = 9 }
    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else { return nil }
    }

    deinit { IOServiceClose(connection) }

    func call(_ message: Message) -> Message? {
        var input = message, output = Message(), size = MemoryLayout<Message>.stride
        let result = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Message>.stride, &output, &size)
        return result == kIOReturnSuccess && output.result == 0 ? output : nil
    }

    static func code(_ name: String) -> UInt32 { name.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
    static func name(_ code: UInt32) -> String { String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, as: UTF8.self) }
    static let floatType = code("flt ")

    func info(_ code: UInt32) -> Message.Info? {
        var message = Message(); message.key = code; message.command = Command.info.rawValue
        return call(message)?.info
    }

    /// Every key holding one float, listed once (a Mac has a couple of thousand keys).
    func floatKeys() -> [Key] {
        var message = Message(); message.key = Self.code("#KEY"); message.command = Command.read.rawValue
        guard let countInfo = info(message.key), countInfo.size == 4 else { return [] }
        message.info = countInfo
        guard let countReply = call(message) else { return [] }
        let count = withUnsafeBytes(of: countReply.bytes) { $0.prefix(4).reduce(0) { $0 << 8 | Int($1) } }
        var keys: [Key] = []
        for index in 0..<min(count, 10_000) {
            var ask = Message(); ask.command = Command.keyAtIndex.rawValue; ask.index = UInt32(index)
            guard let reply = call(ask), let info = info(reply.key), info.type == Self.floatType, info.size == 4 else { continue }
            keys.append(Key(code: reply.key, name: Self.name(reply.key), size: info.size, type: info.type))
        }
        return keys
    }

    /// A key's type and bytes, by its name.
    func value(named name: String) -> (type: UInt32, bytes: [UInt8])? {
        let code = Self.code(name)
        guard let info = info(code), info.size > 0, info.size <= 32 else { return nil }
        var message = Message(); message.key = code; message.command = Command.read.rawValue; message.info = info
        guard let reply = call(message) else { return nil }
        return (info.type, withUnsafeBytes(of: reply.bytes) { Array($0.prefix(Int(info.size))) })
    }

    func float(named name: String) -> Float? {
        guard let (type, bytes) = value(named: name), type == Self.floatType, bytes.count == 4 else { return nil }
        let value = bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        return value.isFinite ? value : nil
    }

    /// An unsigned integer key (ui8, ui16, ui32), big-endian as the SMC keeps them.
    func integer(_ name: String) -> Int? {
        guard let (type, bytes) = value(named: name), [Self.code("ui8 "), Self.code("ui16"), Self.code("ui32")].contains(type) else { return nil }
        return bytes.reduce(0) { $0 << 8 | Int($1) }
    }

    func float(_ key: Key) -> Float? {
        var message = Message(); message.key = key.code; message.command = Command.read.rawValue
        message.info.size = key.size; message.info.type = key.type
        guard let reply = call(message) else { return nil }
        let value = withUnsafeBytes(of: reply.bytes) { $0.loadUnaligned(as: Float.self) }
        return value.isFinite ? value : nil
    }
}
