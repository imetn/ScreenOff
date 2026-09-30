import AppKit
import CoreGraphics
import IOKit
import os

/// 外接显示器的亮度与关屏。
///
/// 亮度滑杆按显示器能力选路，硬件优先：
/// 1. 苹果显示器走 DisplayServices，与内建屏相同；
/// 2. 其他显示器在 Apple 芯片上试 DDC/CI（私有 IOAVService，动态解析，缺符号即跳过）；
/// 3. 都不行就用 Gamma 把画面整体压暗，背光不变。
///
/// 关屏一律用 Gamma 把画面压成全黑：任何显示器、任何接口都有效，进程退出时系统自动恢复颜色设置，
/// 因此不需要落盘快照。硬件亮度只在用户拖滑杆时改动，App 从不自动改它。
@MainActor
final class ExternalDisplayService {
    enum Method: Equatable {
        case native
        case ddc
        case software
    }

    struct Display: Identifiable, Equatable {
        let id: CGDirectDisplayID
        let name: String
        let method: Method
        var brightness: Float
    }

    /// 软件调光的下限：压到 0 就是黑屏，用户会以为显示器坏了。全黑只留给关屏。
    static let softwareMinimum: Float = 0.1

    private(set) var displays: [Display] = []

    /// 苹果显示器与内建屏走同一套 DisplayServices。
    private let builtinBrightness = DisplayBrightnessService()
    private let ddc = DDC()
    private let log = Logger(subsystem: AppLog.subsystem, category: "external-display")

    private var ddcChannels: [CGDirectDisplayID: DDC.Channel] = [:]
    private var ddcMaximum: [CGDirectDisplayID: UInt16] = [:]
    private var ddcTarget: [CGDirectDisplayID: UInt16] = [:]
    private var ddcWriting: Set<CGDirectDisplayID> = []

    private var softwareLevels: [CGDirectDisplayID: Float] = [:]
    private var originalTables: [CGDirectDisplayID: GammaTable] = [:]
    private var isBlackedOut = false

    // MARK: - 枚举

    /// 重新枚举外接显示器并探测调光方式。DDC 探测走后台队列，不卡主线程。
    func refresh() async {
        let ids = Self.externalDisplayIDs()
        var result: [Display] = []
        var remaining: [CGDirectDisplayID] = []
        for id in ids {
            if builtinBrightness.canControl(id), let value = builtinBrightness.brightness(of: id) {
                result.append(Display(id: id, name: Self.name(of: id), method: .native, brightness: value))
            } else {
                remaining.append(id)
            }
        }

        // IOAVService 与 CGDisplay 之间没有公开的对应关系；只有一块非苹果显示器时才能确定配对，
        // 多块时宁可退回软件调光，也不往错的显示器上写。
        let channels = ddc.externalChannels()
        if remaining.count == 1, channels.count == 1, let id = remaining.first, let channel = channels.first,
           let reading = await ddc.read(channel, command: DDC.brightnessCode) {
            ddcChannels[id] = channel
            ddcMaximum[id] = reading.maximum
            let value = Float(reading.current) / Float(reading.maximum)
            result.append(Display(id: id, name: Self.name(of: id), method: .ddc, brightness: min(value, 1)))
            remaining.removeAll()
        }

        for id in remaining {
            let level = softwareLevels[id] ?? 1
            result.append(Display(id: id, name: Self.name(of: id), method: .software, brightness: level))
        }

        let online = Set(ids)
        let ddcIDs = Set(result.filter { $0.method == .ddc }.map(\.id))
        ddcChannels = ddcChannels.filter { ddcIDs.contains($0.key) }
        ddcMaximum = ddcMaximum.filter { ddcIDs.contains($0.key) }
        softwareLevels = softwareLevels.filter { online.contains($0.key) }
        originalTables = originalTables.filter { online.contains($0.key) }
        displays = result.sorted { $0.id < $1.id }
        log.info("外接显示器 \(self.displays.map { "\($0.id):\($0.method)" }.joined(separator: ","), privacy: .public)")
        // 显示器重新配置后系统可能重置了 Gamma，按当前状态重新施加。
        applyGamma()
    }

    // MARK: - 亮度

    func setBrightness(_ value: Float, of id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        var level = min(max(value, 0), 1)
        switch displays[index].method {
        case .native:
            guard builtinBrightness.setBrightness(level, of: id) else { return }
        case .ddc:
            guard let maximum = ddcMaximum[id] else { return }
            ddcTarget[id] = UInt16((level * Float(maximum)).rounded())
            flushDDC(id)
        case .software:
            level = max(level, Self.softwareMinimum)
            softwareLevels[id] = level
            applyGamma()
        }
        displays[index].brightness = level
    }

    /// 拖滑杆会连续触发，DDC 一次写入要几十毫秒：只写最新值，写完再看有没有更新的。
    private func flushDDC(_ id: CGDirectDisplayID) {
        guard !ddcWriting.contains(id), let channel = ddcChannels[id],
              let value = ddcTarget.removeValue(forKey: id) else { return }
        ddcWriting.insert(id)
        Task { [weak self] in
            guard let self else { return }
            let ok = await ddc.write(channel, command: DDC.brightnessCode, value: value)
            if !ok { log.error("DDC 写入失败 display=\(id)") }
            ddcWriting.remove(id)
            flushDDC(id)
        }
    }

    // MARK: - 关屏

    /// 与内建屏的暗屏会话同进同出。
    func setBlackout(_ enabled: Bool) {
        guard enabled != isBlackedOut else { return }
        isBlackedOut = enabled
        applyGamma()
    }

    /// 退出前显式还原；即使走不到这里，进程结束时系统也会恢复颜色设置。
    func restoreAll() {
        isBlackedOut = false
        softwareLevels.removeAll()
        originalTables.removeAll()
        CGDisplayRestoreColorSyncSettings()
    }

    private func applyGamma() {
        var anyDimmed = false
        for display in displays {
            let level: Float = isBlackedOut ? 0 : (display.method == .software ? softwareLevels[display.id] ?? 1 : 1)
            guard level < 0.999 else { continue }
            anyDimmed = true
            if originalTables[display.id] == nil {
                originalTables[display.id] = GammaTable.read(display.id)
            }
            originalTables[display.id]?.apply(scale: level, to: display.id)
        }
        if !anyDimmed, !originalTables.isEmpty {
            originalTables.removeAll()
            CGDisplayRestoreColorSyncSettings()
        }
    }

    // MARK: - 显示器信息

    private static func externalDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        // 镜像中的从属显示器与主显示器共用画面，不单独列出。
        return ids.prefix(Int(count)).filter {
            CGDisplayIsBuiltin($0) == 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
        }
    }

    private static func name(of id: CGDirectDisplayID) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let screen = NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id }
        return screen?.localizedName ?? String(localized: "外接显示器")
    }
}

/// 显示器原始的 Gamma 表。按比例缩放而不是直接写公式，保留用户的颜色描述文件。
private struct GammaTable {
    let red: [CGGammaValue]
    let green: [CGGammaValue]
    let blue: [CGGammaValue]

    static func read(_ id: CGDirectDisplayID) -> GammaTable? {
        let capacity = CGDisplayGammaTableCapacity(id)
        guard capacity > 0 else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red
        var blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, capacity, &red, &green, &blue, &count) == .success, count > 0 else {
            return nil
        }
        let size = Int(count)
        return GammaTable(red: Array(red.prefix(size)), green: Array(green.prefix(size)), blue: Array(blue.prefix(size)))
    }

    func apply(scale: Float, to id: CGDirectDisplayID) {
        let red = red.map { $0 * scale }
        let green = green.map { $0 * scale }
        let blue = blue.map { $0 * scale }
        CGSetDisplayTransferByTable(id, UInt32(red.count), red, green, blue)
    }
}

/// DDC/CI over IOAVService（Apple 芯片）。符号在运行时解析，缺失时整体不可用。
/// 所有 I2C 读写都在串行队列上进行：一次往返要几十毫秒，且同一时刻只能有一个事务。
private final class DDC: @unchecked Sendable {
    struct Channel: @unchecked Sendable {
        let service: CFTypeRef
    }

    static let brightnessCode: UInt8 = 0x10

    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias ReadI2C = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias WriteI2C = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let chipAddress: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51

    private let create: Create?
    private let readI2C: ReadI2C?
    private let writeI2C: WriteI2C?
    private let queue = DispatchQueue(label: "com.frameflowtech.screenoff.ddc")

    init() {
        let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let handle, let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        create = symbol("IOAVServiceCreateWithService", as: Create.self)
        readI2C = symbol("IOAVServiceReadI2C", as: ReadI2C.self)
        writeI2C = symbol("IOAVServiceWriteI2C", as: WriteI2C.self)
    }

    /// 外接显示器对应的 AV 服务。内建屏的服务 Location 为 Embedded，排除在外。
    func externalChannels() -> [Channel] {
        guard let create else { return [] }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator)
            == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var channels: [Channel] = []
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            guard location == "External", let service = create(kCFAllocatorDefault, entry)?.takeRetainedValue() else {
                continue
            }
            channels.append(Channel(service: service))
        }
        return channels
    }

    func read(_ channel: Channel, command: UInt8) async -> (current: UInt16, maximum: UInt16)? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readSync(channel, command: command)) }
        }
    }

    func write(_ channel: Channel, command: UInt8, value: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.writeSync(channel, command: command, value: value)) }
        }
    }

    /// Get VCP：请求 [0x82, 0x01, code, 校验]，应答 11 字节，其中 6–7 为最大值、8–9 为当前值。
    private func readSync(_ channel: Channel, command: UInt8) -> (current: UInt16, maximum: UInt16)? {
        guard let readI2C, send(channel, [0x01, command]) else { return nil }
        usleep(50_000)
        var reply = [UInt8](repeating: 0, count: 11)
        guard readI2C(channel.service, Self.chipAddress, Self.dataAddress, &reply, UInt32(reply.count)) == kIOReturnSuccess
        else { return nil }
        // 应答校验以主机地址 0x50 起算。
        let checksum = reply.dropLast().reduce(UInt8(0x50), ^)
        guard checksum == reply[10], reply[2] == 0x02, reply[3] == 0x00, reply[4] == command else { return nil }
        let maximum = UInt16(reply[6]) << 8 | UInt16(reply[7])
        let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
        guard maximum > 0, current <= maximum else { return nil }
        return (current, maximum)
    }

    /// Set VCP：[0x84, 0x03, code, 高字节, 低字节, 校验]。部分显示器偶尔丢包，按惯例写两遍。
    private func writeSync(_ channel: Channel, command: UInt8, value: UInt16) -> Bool {
        let body: [UInt8] = [0x03, command, UInt8(value >> 8), UInt8(value & 0xFF)]
        var ok = false
        for _ in 0..<2 {
            usleep(10_000)
            ok = send(channel, body) || ok
        }
        return ok
    }

    /// 包头为 0x80 | 长度；校验按 DDC/CI 规定从目标地址 0x6E 与源地址 0x51 起算。
    private func send(_ channel: Channel, _ body: [UInt8]) -> Bool {
        guard let writeI2C else { return false }
        var packet: [UInt8] = [0x80 | UInt8(body.count)] + body
        packet.append(packet.reduce(UInt8(0x6E ^ 0x51), ^))
        return writeI2C(channel.service, Self.chipAddress, Self.dataAddress, &packet, UInt32(packet.count))
            == kIOReturnSuccess
    }
}
