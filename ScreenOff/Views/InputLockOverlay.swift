import AppKit
import SwiftUI

/// 锁定期间的屏幕提示。锁定时键鼠全被吞掉，用户只能靠这块浮层知道怎么解锁。
struct InputLockOverlayView: View {
    let service: InputLockService

    private var stage: InputLockService.Stage { service.stage }
    private var isRestored: Bool { stage == .restored }
    private var isArmed: Bool {
        if case .holding = stage { return true }
        return stage == .readyToRelease
    }

    /// 面板尺寸固定，卡片在其中居中：状态切换时卡片会改变大小，窗口不能跟着跳。
    static let panelSize = NSSize(width: 384, height: 308)

    var body: some View {
        card.frame(width: Self.panelSize.width, height: Self.panelSize.height)
    }

    private var card: some View {
        VStack(spacing: 14) {
            Image(systemName: isRestored ? "checkmark.circle.fill" : "lock.fill")
                .font(.system(size: isRestored ? 26 : 24, weight: .medium))
                .foregroundStyle(isRestored ? Color.green : Color.primary.opacity(0.85))
                .accessibilityHidden(true)

            VStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            if !isRestored {
                keyCombination
                VStack(spacing: 7) {
                    progressTrack
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .padding(.vertical, isRestored ? 26 : 24)
        .frame(width: isRestored ? 240 : 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.24), radius: 24, y: 8)
        .animation(.easeOut(duration: 0.18), value: isRestored)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)。\(hint)")
    }

    /// 按实体键盘的样子画：左 Shift 符号在左，右 Shift 符号在右。
    private var keyCombination: some View {
        HStack(spacing: 8) {
            keyCap(symbolLeading: true)
            Text("+")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            keyCap(symbolLeading: false)
        }
    }

    /// 按住解锁时两个键帽一起亮；只按了一侧就只亮那一侧，告诉用户另一只手还差哪个键。
    private func keyCap(symbolLeading: Bool) -> some View {
        let lit = isArmed || (symbolLeading ? service.leftShiftDown : service.rightShiftDown)
        return HStack(spacing: 5) {
            if symbolLeading { shiftSymbol }
            Text(verbatim: "shift")
                .font(.system(size: 12, weight: .medium))
            if !symbolLeading { shiftSymbol }
        }
        .foregroundStyle(lit ? Color.white : Color.primary.opacity(0.8))
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(lit ? Color.accentColor : Color.primary.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(lit ? 0 : 0.12), lineWidth: 0.5)
        )
        .animation(.easeOut(duration: 0.12), value: lit)
    }

    private var shiftSymbol: some View {
        Image(systemName: "shift").font(.system(size: 11))
    }

    private var progressTrack: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(stage == .readyToRelease ? Color.green : Color.accentColor)
                    .frame(width: max(0, geometry.size.width * progress))
            }
        }
        .frame(height: 4)
        .animation(.linear(duration: 0.05), value: progress)
    }

    private var progress: Double {
        switch stage {
        case .locked: 0
        case .holding(let value): value
        case .readyToRelease, .restored: 1
        }
    }

    private var title: String {
        switch stage {
        case .locked: String(localized: "输入已关闭")
        case .holding: String(localized: "正在解锁")
        case .readyToRelease: String(localized: "松开按键即可解锁")
        case .restored: String(localized: "输入已恢复")
        }
    }

    private var subtitle: String {
        stage == .restored ? String(localized: "键盘与触控板可正常使用") : String(localized: "键盘与触控板已锁定")
    }

    private func heldSeconds(_ progress: Double) -> String {
        let held = String(format: "%.1f", progress * InputLockService.holdDuration)
        return String(localized: "继续按住 · \(held) / 1 秒")
    }

    private var hint: String {
        switch stage {
        case .locked: String(localized: "同时按住左右两个 Shift 1 秒解锁")
        case .holding(let value):
            heldSeconds(value)
        case .readyToRelease, .restored: String(localized: "已按住 1 秒")
        }
    }
}

/// 承载浮层的无边框面板：不抢焦点、不吃事件、跨空间常驻。
///
/// 锁定期间远程端还在用同一块屏幕，浮层不能一直挡在中间：
/// 只在锁定那一刻与本机有人碰键盘、触控板时出现，停手几秒后收起，按住解锁手势期间不收。
@MainActor
final class InputLockOverlayController {
    private static let visibleDuration: Duration = .seconds(3)

    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var hideAt: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    /// 鼠标移动时每帧都会调用，已显示时只顺延收起时间。
    func show(service: InputLockService) {
        // 「已恢复」提示还没收起就重新锁定：换回自动收起的计时。
        if hideAt == nil {
            dismissTask?.cancel()
            dismissTask = nil
        }
        hideAt = clock.now.advanced(by: Self.visibleDuration)
        if panel == nil {
            let panel = makePanel(service: service)
            reposition(panel)
            panel.orderFrontRegardless()
            self.panel = panel
        }
        guard dismissTask == nil else { return }
        dismissTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let hideAt = self.hideAt else { return }
                let remaining = clock.now.duration(to: hideAt)
                if remaining > .zero {
                    try? await Task.sleep(for: remaining)
                } else if service.stage == .locked {
                    dismissNow()
                    return
                } else {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
    }

    /// 解锁后留出「输入已恢复」的提示时间，再收起面板；面板本来没显示就什么也不做。
    func dismissAfterHint() {
        guard panel != nil else { return }
        dismissTask?.cancel()
        hideAt = nil
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            guard !Task.isCancelled else { return }
            self?.dismissNow()
        }
    }

    func dismissNow() {
        dismissTask?.cancel()
        dismissTask = nil
        hideAt = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func makePanel(service: InputLockService) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: InputLockOverlayView.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: InputLockOverlayView(service: service))
        return panel
    }

    private func reposition(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let size = InputLockOverlayView.panelSize
        panel.setContentSize(size)
        // 整屏居中：锁定时菜单栏和 Dock 都不可用，可见区域不再是合适的参考系。
        let frame = screen.frame
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2
        )
        panel.setFrameOrigin(origin)
    }
}
