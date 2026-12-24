import Foundation
import Combine
import UIKit

/// 整个应用的状态：设置、我的设备、与服务器的连接、当前的远程会话、本机的共享状态
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            if oldValue.server != settings.server { SavedHostCode.clear() }
            if oldValue.primaryRelay.needsRestart(settings.primaryRelay) { SharedStore.remove(SharedStore.hostTrustFile) }
            settings.save()
            if oldValue.deviceName != settings.deviceName || oldValue.primaryRelay != settings.primaryRelay ||
                oldValue.relays != settings.relays || oldValue.selectedServer != settings.selectedServer {
                updateControllers(from: oldValue)
            }
        }
    }

    let devices: DeviceStore
    let games: GameStore
    /// 检查更新（见 Updater.swift）
    let updater = Updater()
    private var controllers: [String: ControllerClient] = [:]
    private var foreground = false
    /// 远程页选中的连接。已打开的会话各自持有原来的 ControllerClient。
    @Published private(set) var controller: ControllerClient

    /// 当前的远程会话（同一时间一个，和 Android 一样）
    @Published var session: RemoteSession?
    /// 远程画面全屏显示着
    @Published var showingSession = false {
        didSet {
            Log.info("showingSession -> \(showingSession)")
            session?.setHidden(!showingSession)
            // 在这里推出 / 收回远程画面，不能靠 SwiftUI 的 onChange：远程画面是 .fullScreen 弹出的，
            // 下面的 SwiftUI 视图被移出窗口、不再更新，回到首页和断开时 onChange 不会触发。
            // 放到下一轮：session 和 showingSession 都改完了再同步
            DispatchQueue.main.async { [self] in SessionPresenter.sync(self) }
        }
    }
    /// 每台电脑独立的终端连接；terminal 是当前选择的电脑。
    @Published private(set) var terminals: [TerminalSession] = []
    @Published private(set) var terminal: TerminalSession?
    /// 远程终端全屏显示着（和 showingSession 一样在这里推出 / 收回）
    @Published var showingTerminal = false {
        didSet { DispatchQueue.main.async { [self] in TerminalPresenter.sync(self) } }
    }
    /// 只有当前服务器的连接进度才显示在输入框和设备行里。
    var connectingCode: String? {
        guard let session, session.server == controller.address, session.phase == .connecting else { return nil }
        return session.code
    }
    func terminal(onSelectedServer code: String) -> TerminalSession? {
        terminals.first { $0.server == controller.address && $0.code == code }
    }
    @Published var connectError: String?
    /// 对方要求配对码：弹出对话框
    @Published var pairingFor: PairingRequest?
    /// 广播扩展的实时状态
    @Published var hostLive: HostLive?
    @Published var toast: Toast?
    @Published var tab: Tab = .connect

    enum Tab: Hashable { case connect, share, settings }

    struct PairingRequest: Identifiable {
        var server: String
        var code: String
        var problem: Problem
        /// 是在开终端（输入配对码之后接着开终端）
        var terminal = false
        var viewOnly = false
        var extensionSize: ExtensionResolution? = nil
        var id: String { deviceKey(server, code) + problem.kind + (terminal ? "/terminal" : viewOnly ? "/viewOnly" : extensionSize != nil ? "/extension" : "") }
    }

    struct Toast: Equatable, Identifiable {
        var text: String
        var action: String? = nil
        var id = UUID()
        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    var toastAction: (() -> Void)?
    private var phaseWatch: Timer?
    /// 子对象（设备、游戏、更新、连接、会话）的变化转发给本对象的观察者（iOS 16 的 ObservableObject 只观察本对象）
    private var forwarders: Set<AnyCancellable> = []
    private var controllerForwarder: AnyCancellable?

    private func forward<O: ObservableObject>(_ o: O) {
        o.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &forwarders)
    }

    private func followController() {
        controllerForwarder = controller.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private init() {
        let initial = AppSettings.load()
        settings = initial
        devices = DeviceStore(primary: initial.server)
        games = GameStore(primary: initial.server)
        controller = Self.makeController(initial.selectedRelay.server)
        controllers[controller.address] = controller
        hostLive = HostLive.load()
        forward(devices)
        forward(games)
        forward(updater)
        followController()
        devices.onChange = { [weak self] list in
            guard let self, self.foreground else { return }
            self.controller.watchDevices(list)
        }
        IPC.observe(IPC.hostLive) { [weak self] in
            self?.hostLive = HostLive.load()
            self?.settings.readHostTrust()
        }
        // 扩展被系统停掉时来不及说：隔一会儿看一下状态是不是太旧了
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let live = HostLive.load()
            if live != self.hostLive { self.hostLive = live }
        }
    }

    private static func makeController(_ address: String) -> ControllerClient {
        ControllerClient(address: address, settings: { AppModel.shared.settings }, learnTrust: { server, fp in
            AppModel.shared.settings.learnTrust(server, fp: fp)
        })
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active { settings.readHostTrust() }
        controller.setForeground(active)
        controller.watchDevices(active ? devices.list : [])
    }

    func serverInUse(_ address: String) -> Bool {
        (address == settings.server && sharing) || session?.server == address || terminals.contains { $0.server == address }
    }

    private func updateControllers(from old: AppSettings) {
        for (address, client) in controllers {
            if old.deviceName == settings.deviceName, old.relay(address)?.needsRestart(settings.relay(address)) == false { continue }
            if session?.server == address { closeSession() }
            for t in terminals where t.server == address { closeTerminal(t) }
            controllers[address] = nil
            client.dispose()
        }
        let address = settings.selectedRelay.server
        let next = controllers[address] ?? Self.makeController(address)
        guard controller !== next else { return }
        controllers[address] = next
        controller.watchDevices([])
        controller.setForeground(false)
        controller = next
        followController()
        connectError = nil
        pairingFor = nil
        if foreground {
            controller.setForeground(true)
            controller.watchDevices(devices.list)
        }
    }

    static func deviceName(_ s: AppSettings) -> String {
        let n = s.deviceName.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? UIDevice.current.name : n
    }

    static var osName: String {
        let d = UIDevice.current
        let name = d.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        return "\(name) \(d.systemVersion)"
    }

    /// 完整的版本号（`0.4.1-rc.4`）：Info.plist 的 AirhandVersion（发布时 set-version.mjs 写进 project.yml）；
    /// 没有的话用 CFBundleShortVersionString（只能是 X.Y.Z）
    static var version: String {
        if let full = Bundle.main.object(forInfoDictionaryKey: "AirhandVersion") as? String, !full.isEmpty, !full.hasPrefix("$(") {
            return full
        }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    func show(_ text: String, action: String? = nil, _ f: (() -> Void)? = nil) {
        toastAction = f
        toast = Toast(text: text, action: action)
    }

    // ───────────────────────────── 远程会话 ─────────────────────────────

    /// 连接一台设备（首页输入的控制码、我的设备、配对码对话框）。连接过程留在首页，连上了才进入远程画面
    func connect(code: String, pairing: String? = nil, forgetKey: Bool = false, viewOnly: Bool? = nil,
                 extensionSize: ExtensionResolution? = nil) {
        let only = extensionSize == nil && (viewOnly ?? settings.preferViewOnly)
        if let s = session {
            if s.server == controller.address, s.code == code, s.requestedViewOnly == only, s.extensionSize == extensionSize,
               pairing == nil, s.phase.isActive {
                if s.phase == .live { showingSession = true }
                return
            }
            s.close()
            session = nil
        }
        Log.info("app.connect code=\(code) viewOnly=\(only)")
        let s = RemoteSession(app: self, code: code, forgetKey: forgetKey, pairing: pairing, viewOnly: only, extensionSize: extensionSize)
        forward(s)
        session = s
        connectError = nil
        s.onPhase = { [weak self, weak s] phase in
            guard let self, let s, self.session === s else { return }
            self.onPhase(s, phase)
        }
        s.start()
        Log.info("app.connect: session started")
    }

    private func onPhase(_ s: RemoteSession, _ phase: RemoteSession.Phase) {
        Log.info("onPhase: \(phase) serverMatch=\(s.server == controller.address)")
        switch phase {
        case .live:
            if s.server == controller.address { showingSession = true }
        case .failed(let p):
            session = nil
            showingSession = false
            guard s.server == controller.address else { return }
            if p.needsPairing {
                pairingFor = PairingRequest(server: s.server, code: s.code, problem: p, viewOnly: s.requestedViewOnly, extensionSize: s.extensionSize)
            } else {
                connectError = Messages.problem(p)
            }
        case .ended(let p):
            if !showingSession {
                session = nil
                if s.server == controller.address { connectError = Messages.problem(p) }
            }
        case .closed:
            if session === s { session = nil }
        default: break
        }
    }

    /// 关掉当前会话（断开、取消等待）
    func closeSession() {
        session?.close()
        session = nil
        showingSession = false
    }

    // ───────────────────────────── 远程终端 ─────────────────────────────

    func showTerminal(_ t: TerminalSession) {
        guard terminals.contains(where: { $0 === t }) else { return }
        terminal = t
        t.presented = true
        showingTerminal = true
    }

    func openTerminal(code: String, pairing: String? = nil) {
        if let t = terminal(onSelectedServer: code) {
            if pairing == nil, t.phase.isActive {
                if t.phase == .live || t.presented { showTerminal(t) }
                return
            }
            closeTerminal(t)
        }
        let s = TerminalSession(app: self, code: code, pairing: pairing)
        forward(s)
        terminals.append(s)
        terminal = s
        connectError = nil
        s.onPhase = { [weak self, weak s] phase in
            guard let self, let s, self.terminals.contains(where: { $0 === s }) else { return }
            self.onTerminalPhase(s, phase)
        }
        s.start()
    }

    private func onTerminalPhase(_ s: TerminalSession, _ phase: RemoteSession.Phase) {
        switch phase {
        case .live:
            if terminal === s, !s.presented, s.server == controller.address { showTerminal(s) }
        case .failed(let p):
            closeTerminal(s)
            guard s.server == controller.address else { return }
            if p.needsPairing {
                pairingFor = PairingRequest(server: s.server, code: s.code, problem: p, terminal: true)
            } else {
                connectError = Messages.problem(p)
            }
        case .ended(let p):
            if !showingTerminal || terminal !== s {
                closeTerminal(s)
                if s.server == controller.address { connectError = Messages.problem(p) }
            }
        case .closed:
            closeTerminal(s)
        default: break
        }
    }

    /// 结束这台电脑上的所有标签，不影响其它电脑。
    func closeTerminal(_ t: TerminalSession) {
        terminals.removeAll { $0 === t }
        t.close()
        if terminal === t {
            terminal = nil
            showingTerminal = false
        }
    }

    func closeTerminals() {
        for t in terminals { closeTerminal(t) }
    }

    /// 链接：`airhand://connect/123456?pairing=654321`（分享控制码时可以发这样的链接，点一下就连）
    func open(_ url: URL) {
        guard url.scheme == "airhand", url.host == "connect" || url.host == "c" else { return }
        let code = Code.parse(url.lastPathComponent) ?? Code.find(url.absoluteString)
        guard let code else { return }
        let pairing = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pairing" }?.value
            .flatMap { $0.count == 6 && $0.allSatisfy(\.isNumber) ? $0 : nil }
        tab = .connect
        connect(code: code, pairing: pairing)
    }

    // ───────────────────────────── 共享本机 ─────────────────────────────

    var sharing: Bool { hostLive?.isLive == true }

    /// 更换控制码（没在共享时：下次共享时分配新的；配对码也换一个、配对过的全部忘掉）
    func newHostCode() {
        if sharing {
            HostCommand.send("newCode")
        } else {
            SavedHostCode.clear()
            PairingFile.reset()
            show(L.t("settings_code_reset"))
        }
    }

    func forgetPaired() {
        if sharing { HostCommand.send("forgetPaired") } else { PairingFile.forgetPaired() }
    }
}
