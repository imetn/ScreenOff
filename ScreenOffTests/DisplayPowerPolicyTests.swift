import Foundation
import Testing

@Suite("双态关屏与显示电源策略")
struct DisplayPowerPolicyTests {
    @Test("进入暗屏会话：无人远程时直接真休眠，远程活跃时保持零背光防窥")
    func entryPhaseDecisions() {
        // 自动关屏到点且无远程活跃 -> 真休眠断电
        let idleAsleep = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: false,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 125,
            anyInputIdleSeconds: 125,
            hasExternalDisplayPreventer: false
        )
        #expect(idleAsleep == .displayAsleep)

        // 自动关屏到点但远程近期仍在操作（anyInputIdle < idleDelay）-> 零背光防窥
        let activeRemote = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: false,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 125,
            anyInputIdleSeconds: 8,
            hasExternalDisplayPreventer: false
        )
        #expect(activeRemote == .remoteDimmed)

        // 自动关屏到点但有第三方进程持有显示防休眠断言 -> 零背光防窥
        let externalPreventer = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: false,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 125,
            anyInputIdleSeconds: 125,
            hasExternalDisplayPreventer: true
        )
        #expect(externalPreventer == .remoteDimmed)

        // 显式开启远程模式时保持零背光防窥不睡屏；仅开启输入锁且无人远程时允许正常进入真休眠断电
        let inRemoteMode = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: true,
            remoteModeActive: true,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 0.2,
            anyInputIdleSeconds: 0.2,
            hasExternalDisplayPreventer: false
        )
        #expect(inRemoteMode == .remoteDimmed)

        let inInputLockIdle = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: false,
            remoteModeActive: false,
            inputLockActive: true,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 300,
            anyInputIdleSeconds: 300,
            hasExternalDisplayPreventer: false
        )
        #expect(inInputLockIdle == .displayAsleep)
    }

    @Test("手动点击关屏区分本机点击与远程点击")
    func manualEntryDistinguishesLocalVsRemoteClick() {
        // 本机键鼠刚点了关闭屏幕 -> 立即真休眠断电
        let localClick = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: true,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 0.1,
            anyInputIdleSeconds: 0.1,
            hasExternalDisplayPreventer: false
        )
        #expect(localClick == .displayAsleep)

        // 远程鼠标刚点了关闭屏幕（物理空闲很久，但任意输入刚发生）-> 先零背光防窥，不踢掉远程
        let remoteClick = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: true,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 600,
            anyInputIdleSeconds: 0.1,
            hasExternalDisplayPreventer: false
        )
        #expect(remoteClick == .remoteDimmed)

        // 无法触发显示器睡眠时，统一降级到零背光
        let cannotSleep = DisplayPowerPolicy.targetPhaseOnEntry(
            manual: true,
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: false,
            isInputMonitoringReliable: true,
            idleDelay: 120,
            physicalIdleSeconds: 0.1,
            anyInputIdleSeconds: 0.1,
            hasExternalDisplayPreventer: false
        )
        #expect(cannotSleep == .remoteDimmed)
    }

    @Test("远程零背光态空闲回落到真休眠的条件判断")
    func remoteDimmedToSleepTransition() {
        // 远程停止输入且停留满 idleDelay，且无外部断言 -> 回落真休眠（输入锁开启时同样允许）
        #expect(DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 120,
            secondsInRemoteDimmed: 120,
            hasExternalDisplayPreventer: false
        ))
        #expect(DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: false,
            inputLockActive: true,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 120,
            secondsInRemoteDimmed: 120,
            hasExternalDisplayPreventer: false
        ))

        // 刚被远程 Wake Up Display 唤醒（停留未满 idleDelay），即使还没动鼠标也不立刻睡回去
        #expect(!DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 500,
            secondsInRemoteDimmed: 15,
            hasExternalDisplayPreventer: false
        ))

        // 远程仍在操作（anyInputIdle < idleDelay）-> 不睡
        #expect(!DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 30,
            secondsInRemoteDimmed: 300,
            hasExternalDisplayPreventer: false
        ))

        // 显式远程模式或外部显示断言存在 -> 不睡
        #expect(!DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: true,
            inputLockActive: false,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 300,
            secondsInRemoteDimmed: 300,
            hasExternalDisplayPreventer: false
        ))
        #expect(!DisplayPowerPolicy.shouldTransitionRemoteDimmedToSleep(
            remoteModeActive: false,
            inputLockActive: false,
            canSleepDisplay: true,
            idleDelay: 120,
            anyInputIdleSeconds: 300,
            secondsInRemoteDimmed: 300,
            hasExternalDisplayPreventer: true
        ))
    }

    @Test("屏幕唤醒事件分类：远程唤醒接管零背光，物理唤醒和未授权降级安全点亮")
    func screenWakeActions() {
        // 非暗屏会话 -> 忽略
        #expect(DisplayPowerPolicy.actionOnScreenWake(
            dimPhase: .none,
            isInputMonitoringReliable: true,
            hasRecentPhysicalInput: false,
            inputLockActive: false
        ) == .ignore)

        // 真休眠中被远程唤醒（无物理输入、HID 可靠）-> 立刻接管零背光防窥
        #expect(DisplayPowerPolicy.actionOnScreenWake(
            dimPhase: .displayAsleep,
            isInputMonitoringReliable: true,
            hasRecentPhysicalInput: false,
            inputLockActive: false
        ) == .adoptRemoteDimmed)

        // 真休眠中被本机物理键鼠唤醒 -> 退出会话恢复原亮度
        #expect(DisplayPowerPolicy.actionOnScreenWake(
            dimPhase: .displayAsleep,
            isInputMonitoringReliable: true,
            hasRecentPhysicalInput: true,
            inputLockActive: false
        ) == .exitToLit)

        // 输入监控未授权（降级模式）-> 安全退出点亮，防止本机用户被锁在黑屏中
        #expect(DisplayPowerPolicy.actionOnScreenWake(
            dimPhase: .displayAsleep,
            isInputMonitoringReliable: false,
            hasRecentPhysicalInput: false,
            inputLockActive: false
        ) == .exitToLit)

        // 输入锁定期间 -> 任何非解锁唤醒保持零背光
        #expect(DisplayPowerPolicy.actionOnScreenWake(
            dimPhase: .displayAsleep,
            isInputMonitoringReliable: false,
            hasRecentPhysicalInput: true,
            inputLockActive: true
        ) == .adoptRemoteDimmed)
    }

    @Test("电源断言策略在真休眠断电态必须释放显示器防休眠断言")
    func powerPolicyReleasesDisplayAssertionWhenDisplayAsleep() {
        let asleep = ScreenOffPowerPolicy(
            keepAwake: true,
            automaticScreenOff: true,
            canControlDisplay: true,
            remoteMode: false,
            dimPhase: .displayAsleep
        )
        #expect(asleep.preventSystemIdleSleep)
        #expect(!asleep.preventDisplayIdleSleep)

        let remoteDimmed = ScreenOffPowerPolicy(
            keepAwake: true,
            automaticScreenOff: true,
            canControlDisplay: true,
            remoteMode: false,
            dimPhase: .remoteDimmed
        )
        #expect(remoteDimmed.preventSystemIdleSleep)
        #expect(remoteDimmed.preventDisplayIdleSleep)

        let litWithAutoOff = ScreenOffPowerPolicy(
            keepAwake: false,
            automaticScreenOff: true,
            canControlDisplay: true,
            remoteMode: false,
            dimPhase: .none
        )
        #expect(!litWithAutoOff.preventSystemIdleSleep)
        #expect(litWithAutoOff.preventDisplayIdleSleep)
    }
}
