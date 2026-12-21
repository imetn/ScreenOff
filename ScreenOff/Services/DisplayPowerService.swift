import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// 显示器电源控制与状态探测服务。
///
/// 在 Apple Silicon + macOS 14+ 上，`SLSDisplayManagerRequestDisplaysIdle` 需要苹果私有 entitlement
/// (`com.apple.private.SkyLight.displaycontrol`)，第三方 App 不能直接调用；
/// 旧的 `IODisplayWrangler` `IORequestIdle` 属性在新系统上也不再触发内建面板休眠。
/// 因此优先通过非特权 `/usr/bin/pmset displaysleepnow` 触发系统级显示器睡眠，失败时再回退尝试 IOKit。
@MainActor
final class DisplayPowerService {
    private nonisolated static let pmsetPath = "/usr/bin/pmset"
    private let log = Logger(subsystem: AppLog.subsystem, category: "display-power")

    /// 当前系统是否具备触发显示器睡眠的能力。
    let canSleepDisplay: Bool

    init() {
        canSleepDisplay = FileManager.default.isExecutableFile(atPath: Self.pmsetPath)
            || Self.hasDisplayWrangler()
    }

    /// 内建显示器是否已进入系统级睡眠状态。
    var isBuiltinDisplayAsleep: Bool {
        guard let builtin = builtinDisplayID() else { return false }
        return CGDisplayIsAsleep(builtin) != 0
    }

    /// 请求系统级显示器睡眠（仅休眠显示器，不触发整机睡眠）。
    /// 在后台线程执行外部进程，绝不阻塞主线程与 HID 回调。
    @discardableResult
    func sleepDisplay() async -> Bool {
        if FileManager.default.isExecutableFile(atPath: Self.pmsetPath) {
            let status = await runPmsetDisplaySleepNow()
            if status == 0 {
                log.info("已触发系统显示器睡眠（pmset displaysleepnow）")
                return true
            }
            log.error("pmset displaysleepnow 返回非零退出码 \(status)，尝试 IOKit 回退")
        }
        let fallbackOK = Self.requestDisplayWranglerIdle()
        if fallbackOK {
            log.info("已通过 IODisplayWrangler 请求显示器睡眠")
        } else {
            log.error("触发显示器睡眠失败")
        }
        return fallbackOK
    }

    /// 主动唤醒处于睡眠状态的显示器（例如用户在显示休眠态通过菜单点亮屏幕）。
    @discardableResult
    func wakeDisplay() -> Bool {
        var assertionID: IOPMAssertionID = 0
        let result = IOPMAssertionDeclareUserActivity(
            "Screen Off: wake display" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if result != kIOReturnSuccess {
            log.error("唤醒显示器失败 code=\(result)")
            return false
        }
        return true
    }

    /// 查询是否存在除本进程外的其他进程持有阻止显示器睡眠的显式断言
    ///（`PreventUserIdleDisplaySleep` 或 `NoDisplaySleepAssertion`）。
    ///
    /// 不检查 `UserIsActive`：实测当系统设置为 `displaysleep = 0` 时，旧的 `UserIsActive`
    /// 断言不会超时清理，会长期滞留数小时；远程活跃度由输入空闲计时与唤醒事件联合判断。
    func hasExternalDisplaySleepPreventer(ignoringPID: pid_t = getpid()) -> Bool {
        var assertionsRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertionsRef) == kIOReturnSuccess,
              let byProcess = assertionsRef?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else {
            return false
        }

        for (pidNumber, assertions) in byProcess {
            if pid_t(pidNumber.int32Value) == ignoringPID { continue }
            for assertion in assertions {
                let type = assertion["AssertType"] as? String ?? ""
                let level = (assertion["AssertLevel"] as? NSNumber)?.intValue ?? 0
                guard level > 0 else { continue }
                if type == kIOPMAssertionTypePreventUserIdleDisplaySleep
                    || type == kIOPMAssertionTypeNoDisplaySleep
                {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 私有实现

    private func builtinDisplayID() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    private func runPmsetDisplaySleepNow() async -> Int32 {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Self.pmsetPath)
            process.arguments = ["displaysleepnow"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            } catch {
                return -1
            }
        }.value
    }

    private static func hasDisplayWrangler() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }

    private static func requestDisplayWranglerIdle() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntrySetCFProperty(service, "IORequestIdle" as CFString, kCFBooleanTrue) == kIOReturnSuccess
    }
}
