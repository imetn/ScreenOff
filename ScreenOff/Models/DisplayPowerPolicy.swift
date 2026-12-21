import Foundation

/// 暗屏会话的运行阶段：
/// - `none`：屏幕正常点亮，未在暗屏会话中。
/// - `remoteDimmed`：远程零背光防窥态（显示管线供电、背光压至 0，保证远程桌面采流且物理屏幕不亮）。
/// - `displayAsleep`：硬件休眠断电态（已保存原亮度并压至 0，已释放显示防休眠断言并触发系统显示器睡眠）。
enum ScreenOffDimPhase: Equatable, Sendable {
    case none
    case remoteDimmed
    case displayAsleep
}

/// 收到 `screensDidWakeNotification` 后的状态机决策。
enum ScreenWakeAction: Equatable, Sendable {
    /// 当前未处于暗屏会话，不干预。
    case ignore
    /// 属于远程唤醒（或输入已锁定），立刻切入远程零背光防窥态并把背光压回 0。
    case adoptRemoteDimmed
    /// 属于本机物理输入唤醒（或输入监控未授权无法区分），退出暗屏会话并恢复原亮度。
    case exitToLit
}

/// 双态关屏的纯逻辑决策：无系统调用副作用，直接由单元测试覆盖所有状态边界。
enum DisplayPowerPolicy {
    /// 判定“手动点击关屏”是否来自远程注入操作的最近时间窗口（秒）。
    static let manualRemoteDetectionWindow: TimeInterval = 3.0

    /// 进入暗屏会话时决定目标阶段：无人远程时进入真休眠断电，远程活跃或显式远程模式下进入零背光防窥。
    /// 「关闭输入」仅锁定本机键鼠防误触，与显示器是否进入硬件休眠正交，因此不阻断真休眠。
    static func targetPhaseOnEntry(
        manual: Bool,
        remoteModeActive: Bool,
        inputLockActive: Bool,
        canSleepDisplay: Bool,
        isInputMonitoringReliable: Bool,
        idleDelay: TimeInterval,
        physicalIdleSeconds: TimeInterval,
        anyInputIdleSeconds: TimeInterval,
        hasExternalDisplayPreventer: Bool
    ) -> ScreenOffDimPhase {
        _ = inputLockActive
        guard canSleepDisplay, !remoteModeActive else {
            return .remoteDimmed
        }

        if manual {
            // 通过远程桌面点击菜单栏「关闭屏幕」时，本机物理键鼠长时间无输入，但合成输入刚刚发生。
            // 此时保持零背光防窥而不立刻睡屏锁死当前远程画面；远程空闲后再自动回落真休眠。
            if isInputMonitoringReliable,
               physicalIdleSeconds >= manualRemoteDetectionWindow,
               anyInputIdleSeconds < manualRemoteDetectionWindow
            {
                return .remoteDimmed
            }
            return .displayAsleep
        }

        // 自动关屏到点：若有其他进程阻止显示器睡眠，或本机空闲但远程近期仍有输入，先维持零背光防窥。
        if hasExternalDisplayPreventer {
            return .remoteDimmed
        }
        if isInputMonitoringReliable, anyInputIdleSeconds < idleDelay {
            return .remoteDimmed
        }
        return .displayAsleep
    }

    /// 处于远程零背光态时，判断是否可以自动回落到硬件休眠断电态。
    /// 「关闭输入」开着时同样允许在远程断开并空闲满 `idleDelay` 后转入硬件休眠，锁定继续生效。
    static func shouldTransitionRemoteDimmedToSleep(
        remoteModeActive: Bool,
        inputLockActive: Bool,
        canSleepDisplay: Bool,
        idleDelay: TimeInterval,
        anyInputIdleSeconds: TimeInterval,
        secondsInRemoteDimmed: TimeInterval,
        hasExternalDisplayPreventer: Bool
    ) -> Bool {
        _ = inputLockActive
        guard !remoteModeActive, canSleepDisplay, !hasExternalDisplayPreventer else {
            return false
        }
        return anyInputIdleSeconds >= idleDelay && secondsInRemoteDimmed >= idleDelay
    }

    /// 显示器从睡眠被唤醒时的决策。
    static func actionOnScreenWake(
        dimPhase: ScreenOffDimPhase,
        isInputMonitoringReliable: Bool,
        hasRecentPhysicalInput: Bool,
        inputLockActive: Bool
    ) -> ScreenWakeAction {
        guard dimPhase != .none else { return .ignore }
        if inputLockActive { return .adoptRemoteDimmed }
        // 输入监控未授权时无法区分本机物理键鼠与远程唤醒，为避免把本机用户锁在黑屏中，安全退出会话点亮。
        guard isInputMonitoringReliable else { return .exitToLit }
        return hasRecentPhysicalInput ? .exitToLit : .adoptRemoteDimmed
    }
}
