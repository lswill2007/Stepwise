import SwiftUI
#if os(iOS)
import PencilKit
#endif

// MARK: - 手指防误触

/// 用笔写字时，手掌、小指、扶着屏幕的手指碰到屏幕都不算：不滚动、不缩放、不点到按钮、不选中文字。
///
/// 笔“在用”= 悬在屏幕上方（支持悬停的 iPad）、落在屏幕上、或刚抬起不到一秒。这段时间里新落下的手指触摸
/// 被挂在整个窗口上的一个手势收走：它一生效，这些触摸在视图里被取消，别的手势（滚动、捏合、点按）也开始不了。
/// 手掌先落下、笔跟着落下时，把已经在屏幕上、还没开始滚动的手指一起收走。
/// 已经在滚动的手指不管（那是有意的），笔也从来不拦。笔拿开后手指照常用
enum PalmGuard {
    static let storageKey = "palmGuardEnabled"
    static let drawingGestureName = "stepwise.ink.drawing"

    /// 默认打开；在笔的参数面板里可以关
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: storageKey) as? Bool ?? true }

    #if os(iOS)
    /// 笔抬起后多久之内手指还不算（一笔和下一笔之间）
    fileprivate static let liftGrace: CFTimeInterval = 0.8
    /// 笔从屏幕上方拿开后多久之内手指还不算
    fileprivate static let hoverGrace: CFTimeInterval = 0.4
    /// 悬停这么久没有新的消息就当笔已经拿开了（结束的那一下万一没收到，不能一直挡着手指）
    private static let hoverStale: CFTimeInterval = 5

    fileprivate static var pencilsDown: Int { pencilTouches.count }
    /// 落在屏幕上的笔
    fileprivate static var pencilTouches = Set<UITouch>()

    /// PencilKit 的书写手势（画布把自己的那个标了名字，见 PadCanvasView.syncTouchWatcher）
    fileprivate static func isDrawingGesture(_ gesture: UIGestureRecognizer) -> Bool {
        gesture.name == drawingGestureName || gesture.view is PKCanvasView
            || String(describing: type(of: gesture)).hasPrefix("PK")
    }
    fileprivate static var hovering = false
    fileprivate static var lastHover: CFTimeInterval = 0
    fileprivate static var graceUntil: CFTimeInterval = 0

    /// 笔正在用：这时落下的手指不算
    static var pencilActive: Bool {
        #if targetEnvironment(simulator)
        // 模拟器里没有笔：测试时当成笔一直在用
        if UserDefaults.standard.bool(forKey: "palmGuardTestPencilActive") { return true }
        #endif
        let now = CACurrentMediaTime()
        if pencilsDown > 0 { return true }
        if hovering && now - lastHover < hoverStale { return true }
        return now < graceUntil
    }

    fileprivate static func extendGrace(_ seconds: CFTimeInterval) {
        graceUntil = max(graceUntil, CACurrentMediaTime() + seconds)
    }

    /// 挂到窗口上（每个窗口一次）
    static func install(on window: UIWindow) {
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is FingerGuard }) else { return }
        let guardGesture = FingerGuard()
        let pencil = PencilWatch()
        pencil.onDown = { [weak guardGesture] in guardGesture?.claimTracked() }
        window.addGestureRecognizer(guardGesture)
        window.addGestureRecognizer(pencil)
        window.addGestureRecognizer(PencilHoverWatch())
    }
    #endif
}

#if os(iOS)
/// 收走手指触摸的手势。平时只看着（不影响任何东西）；笔在用时生效，把手里的触摸从视图和别的手势那里拿走
private final class FingerGuard: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var tracked = Set<UITouch>()

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        delegate = self
    }

    private var isClaiming: Bool { state == .began || state == .changed }

    /// 别的手势先开始了也不让它把这个手势弄失败：笔在用时落下的手指一定收走
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    /// 只拦正拿着这些手指触摸的手势（滚动、捏合、点按）。
    /// 不碰这些手指的手势不拦，手里有笔的手势不拦，书写手势也不拦：手掌按着不动时，笔照样写、照样点
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        let other = preventedGestureRecognizer
        if other is InkTouchWatcher || PalmGuard.isDrawingGesture(other) { return false }
        if PalmGuard.pencilTouches.contains(where: { $0.gestureRecognizers?.contains(other) == true }) { return false }
        return tracked.contains { $0.gestureRecognizers?.contains(other) == true }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type == .direct, PalmGuard.isEnabled else { return false }
        #if targetEnvironment(simulator)
        // 测试：只管落在这块地方（窗口坐标 "x,y,宽,高"）的手指，别处的当成笔拿开以后才落下的
        if let text = UserDefaults.standard.string(forKey: "palmGuardTestRegion"), let view {
            let n = text.split(separator: ",").compactMap { Double($0) }
            if n.count == 4, !CGRect(x: n[0], y: n[1], width: n[2], height: n[3]).contains(touch.location(in: view)) {
                return false
            }
        }
        #endif
        // 已经收着手掌、笔却拿开了：新落下的手指是来用的，不归这个手势
        if isClaiming && !PalmGuard.pencilActive { return false }
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        tracked.formUnion(touches)
        if PalmGuard.pencilActive { claim() }
        #if targetEnvironment(simulator)
        // 测试：手指落下这么多秒后当成笔落下了（手掌先到、笔后到）
        let delay = UserDefaults.standard.double(forKey: "palmGuardTestPencilDownAfter")
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.claimTracked() }
        }
        #endif
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .began { state = .changed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        tracked.subtract(touches)
        guard tracked.isEmpty else { return }
        state = isClaiming ? .ended : .failed
    }

    override func reset() {
        super.reset()
        tracked = []
    }

    /// 笔落下了：已经在屏幕上、还没被别的手势用起来的手指一起收走
    func claimTracked() {
        guard PalmGuard.isEnabled, !tracked.isEmpty else { return }
        claim()
    }

    private func claim() {
        if state == .possible { state = .began }
    }
}

/// 只看不拦：数着落在屏幕上的笔
private final class PencilWatch: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onDown: () -> Void = {}
    private var touches = Set<UITouch>()

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        delegate = self
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        self.touches.formUnion(touches)
        PalmGuard.pencilTouches.formUnion(touches)
        onDown()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        self.touches.subtract(touches)
        PalmGuard.pencilTouches.subtract(touches)
        PalmGuard.extendGrace(PalmGuard.liftGrace)
        if self.touches.isEmpty { state = .failed }
    }

    override func reset() {
        super.reset()
        if !touches.isEmpty { PalmGuard.extendGrace(PalmGuard.liftGrace) }
        PalmGuard.pencilTouches.subtract(touches)
        touches = []
    }
}

/// 只看不拦：笔悬在屏幕上方。触控板的指针也会悬停，它离屏幕的高度一直是 0；笔悬着时高度大于 0
private final class PencilHoverWatch: UIHoverGestureRecognizer, UIGestureRecognizerDelegate {
    private var isPencil = false

    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(hovered))
        cancelsTouchesInView = false
        delegate = self
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func hovered() {
        switch state {
        case .began, .changed:
            if zOffset > 0 { isPencil = true }
            guard isPencil else { return }
            PalmGuard.hovering = true
            PalmGuard.lastHover = CACurrentMediaTime()
        default:
            if isPencil {
                PalmGuard.hovering = false
                PalmGuard.extendGrace(PalmGuard.hoverGrace)
            }
            isPencil = false
        }
    }
}
#endif
