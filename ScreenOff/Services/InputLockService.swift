import AppKit
import ApplicationServices
@preconcurrency import CoreGraphics
import Observation
import os

/// 关闭输入：用 CGEventTap 吞掉本机键盘、触控板与鼠标事件，远程注入的事件照常放行，
/// 同时按住左右两个 Shift 一秒解锁。
///
/// 安全约束（每一条都是防锁死的必要条件）：
/// 1. 拦截只在本进程存活期间有效。崩溃、被强杀或正常退出时系统立刻回收 tap，输入自动恢复；
///    锁定状态从不落盘，任何一次启动都从未锁定开始；
/// 2. 系统因回调超时禁用 tap 时立即重新启用，不让「显示已锁定」与「其实没拦住」脱节；
/// 3. 只吞硬件事件。远程控制软件用 `CGEventPost` 注入的事件带着发送进程的 pid，硬件事件为 0，
///    前者原样放行，远程端因此始终能操作，也始终能在菜单里恢复输入；
/// 4. 解锁手势只用 Shift。系统设置能改 Fn、Control、Option、Command 与大写锁定，改不了 Shift；
///    旧的 Fn + Delete 还会被键盘驱动翻译成「向前删除」，在实体键盘上从未生效过；
/// 5. systemDefined 事件默认放行，亮度、音量等硬件键在锁定期间仍然可用；
///    只有远程模式下的全黑锁定才吞掉本机的屏幕与键盘亮度键。
@MainActor
@Observable
final class InputLockService {
    /// 解锁手势的阶段，浮层直接渲染它。
    enum Stage: Equatable {
        case locked
        case holding(progress: Double)
        case readyToRelease
        case restored
    }

    /// 锁定期间发生的事，控制器据此同步浮层与屏幕。解锁手势发生在事件回调内部，外部只能由此得知。
    enum Event {
        case locked
        /// `byLocalGesture` 为真表示有人在电脑前用手势解锁。
        case unlocked(byLocalGesture: Bool)
        /// 本机键盘或触控板有输入被吞掉。鼠标移动时会高频触发，接收方必须足够轻。
        case localInputBlocked
    }

    /// 需要按住的时长，和浮层提示文案保持一致。
    static let holdDuration: TimeInterval = 1.0
    /// IOLLEvent.h 的 NX_DEVICELSHIFTKEYMASK / NX_DEVICERSHIFTKEYMASK：左右 Shift 各自的设备位。
    private static let leftShiftMask: UInt64 = 0x02
    private static let rightShiftMask: UInt64 = 0x04
    private static let progressInterval: TimeInterval = 0.04
    private static let pointerMoveTypes: Set<CGEventType> = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]
    /// NX_SYSDEFINED 事件类型与其中的辅助键子类型（NX_SUBTYPE_AUX_CONTROL_BUTTONS）。
    private static let systemDefinedType: UInt32 = 14
    private static let auxControlSubtype: Int16 = 8
    /// ev_keymap.h：屏幕亮度加减（2、3）与键盘背光加减、开关（21、22、23）。
    private static let brightnessKeys: Set<Int> = [2, 3, 21, 22, 23]

    private(set) var isLocked = false
    private(set) var stage: Stage = .locked
    /// 本机左右 Shift 是否按着，浮层据此点亮对应的键帽。
    private(set) var leftShiftDown = false
    private(set) var rightShiftDown = false
    /// 最近一次锁定失败的原因，nil 表示没有未处理的失败。
    private(set) var lastError: String?

    @ObservationIgnored var onEvent: (@MainActor (Event) -> Void)?
    /// 为真时连本机的亮度键也吞掉，由控制器在远程模式下锁定时打开，解锁即关闭。
    @ObservationIgnored var blocksBrightnessKeys = false

    @ObservationIgnored private var tap: CFMachPort?
    @ObservationIgnored private var runLoopSource: CFRunLoopSource?
    @ObservationIgnored private var holdStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var restoredTask: Task<Void, Never>?
    @ObservationIgnored private let clock = ContinuousClock()
    /// 本次锁定的计数，只在解锁时写一行日志，用于实机核对哪些事件被拦、哪些被放行。
    @ObservationIgnored private var blockedCount = 0
    @ObservationIgnored private var passedCount = 0
    @ObservationIgnored private var passedSources: Set<Int64> = []
    /// 指针应停留的位置。吞掉事件拦不住指针：系统在事件到达 tap 之前就已移动了它，
    /// 所以本机移动后要拉回这里；远程移动则更新这里。
    @ObservationIgnored private var pointerAnchor: CGPoint?
    @ObservationIgnored private let log = Logger(subsystem: AppLog.subsystem, category: "input-lock")

    /// 是否已取得辅助功能授权。界面读这份缓存，否则 SwiftUI 无从得知授权在系统设置里发生了变化。
    private(set) var hasAccess = AXIsProcessTrusted()

    /// 向系统重新查询授权状态并刷新缓存；加锁等内部判断一律走它，避免读到过期值。
    @discardableResult
    func refreshAccess() -> Bool {
        let granted = AXIsProcessTrusted()
        if granted != hasAccess { hasAccess = granted }
        return granted
    }

    /// 弹出系统授权引导。只在用户主动点击「关闭输入」而尚未授权时调用。
    func requestAccess() {
        // 常量本身在 Swift 6 下不是并发安全的可变全局，这里直接用它的取值。
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 开始锁定。失败时保持未锁定，并把原因写进 `lastError`。
    @discardableResult
    func lock() -> Bool {
        guard !isLocked else { return true }
        restoredTask?.cancel()
        restoredTask = nil
        guard refreshAccess() else {
            lastError = String(localized: "未取得「辅助功能」权限，无法关闭输入")
            requestAccess()
            log.notice("关闭输入被拒：缺少辅助功能授权")
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << Self.systemDefinedType)

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: inputLockTapCallback,
            userInfo: context
        ) else {
            lastError = String(localized: "系统拒绝创建事件拦截，关闭输入不可用")
            log.error("CGEvent.tapCreate 失败")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        runLoopSource = source
        isLocked = true
        stage = .locked
        lastError = nil
        leftShiftDown = false
        rightShiftDown = false
        pointerAnchor = CGEvent(source: nil)?.location
        blockedCount = 0
        passedCount = 0
        passedSources = []
        log.notice("输入已锁定")
        onEvent?(.locked)
        return true
    }

    /// 解除锁定。`showRestoredHint` 为假时用于退出流程，不再留提示。
    func unlock(showRestoredHint: Bool = true) {
        release(byLocalGesture: false, showRestoredHint: showRestoredHint)
    }

    private func release(byLocalGesture: Bool, showRestoredHint: Bool) {
        cancelHold()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        leftShiftDown = false
        rightShiftDown = false
        guard isLocked else { return }
        isLocked = false
        let sources = passedSources.sorted().map(String.init).joined(separator: ",")
        log.notice("输入已恢复 gesture=\(byLocalGesture) 拦截本机事件=\(self.blockedCount) 放行注入事件=\(self.passedCount) 来源pid=[\(sources, privacy: .public)]")
        onEvent?(.unlocked(byLocalGesture: byLocalGesture))
        guard showRestoredHint else {
            stage = .locked
            return
        }
        stage = .restored
        restoredTask?.cancel()
        restoredTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, !isLocked else { return }
            stage = .locked
        }
    }

    // MARK: - 事件处理

    /// 在主线程由 C 回调转入。返回 nil 表示吞掉事件。
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            log.notice("事件拦截被系统禁用，已重新启用")
            return nil
        }
        guard isLocked else { return Unmanaged.passUnretained(event) }

        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        if type.rawValue == Self.systemDefinedType {
            guard blocksBrightnessKeys, sourcePID == 0, Self.isBrightnessKey(event) else {
                return Unmanaged.passUnretained(event)
            }
            blockedCount += 1
            return nil
        }
        let movesPointer = Self.pointerMoveTypes.contains(type)
        guard sourcePID == 0 else {
            if movesPointer { pointerAnchor = event.location }
            passedCount += 1
            passedSources.insert(sourcePID)
            return Unmanaged.passUnretained(event)
        }

        blockedCount += 1
        if movesPointer, let pointerAnchor { CGWarpMouseCursorPosition(pointerAnchor) }
        if type == .flagsChanged {
            let raw = event.flags.rawValue
            let left = raw & Self.leftShiftMask != 0
            let right = raw & Self.rightShiftMask != 0
            if left != leftShiftDown { leftShiftDown = left }
            if right != rightShiftDown { rightShiftDown = right }
            if left && right { beginHold() } else { finishHold() }
        }
        // 这一下可能恰好完成了解锁手势，解锁后不能再把提示叫出来。
        if isLocked { onEvent?(.localInputBlocked) }
        return nil
    }

    private static func isBrightnessKey(_ event: CGEvent) -> Bool {
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == auxControlSubtype else { return false }
        return brightnessKeys.contains((nsEvent.data1 & 0xFFFF_0000) >> 16)
    }

    private func beginHold() {
        guard holdStartedAt == nil else { return }  // 按住期间其他修饰键变化不重新计时
        let start = clock.now
        holdStartedAt = start
        stage = .holding(progress: 0)
        holdTask?.cancel()
        holdTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int(Self.progressInterval * 1000)))
                guard !Task.isCancelled, let self, isLocked, holdStartedAt == start else { return }
                let elapsed = clock.now - start
                let progress = min(1, elapsed / .seconds(Self.holdDuration))
                if progress >= 1 {
                    stage = .readyToRelease
                    return
                }
                stage = .holding(progress: progress)
            }
        }
    }

    /// 松开任一 Shift：按满时长才解锁，否则回到等待状态。
    private func finishHold() {
        guard holdStartedAt != nil else { return }
        let completed = stage == .readyToRelease
        cancelHold()
        if completed {
            release(byLocalGesture: true, showRestoredHint: true)
        } else {
            stage = .locked
        }
    }

    private func cancelHold() {
        holdTask?.cancel()
        holdTask = nil
        holdStartedAt = nil
    }
}

private extension Duration {
    /// 以秒为单位的比值，用于把按住时长换算成进度。
    static func / (lhs: Duration, rhs: Duration) -> Double {
        let left = Double(lhs.components.seconds) + Double(lhs.components.attoseconds) * 1e-18
        let right = Double(rhs.components.seconds) + Double(rhs.components.attoseconds) * 1e-18
        guard right > 0 else { return 0 }
        return left / right
    }
}

/// C 回调必须是无捕获的函数指针；tap 加在主 run loop 上，因此回调始终在主线程。
private let inputLockTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<InputLockService>.fromOpaque(userInfo).takeUnretainedValue()
    return MainActor.assumeIsolated { service.handle(type: type, event: event) }
}
