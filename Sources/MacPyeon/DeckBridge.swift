import AppKit
import Combine
import CoreAudio
import MacPyeonCore
import Security

/// 맥편해덱(아이폰 버튼판)의 요청을 받는 통로.
/// 네트워크가 아니라 이 맥의 같은 사용자만 닿는 Unix 소켓이고, 사용자가 허용한 앱의 정해진 동작만 받는다.
final class DeckBridge: ObservableObject {
    static let shared = DeckBridge()
    static let deckBundleID = "kr.macpyeon.MacPyeonDeck"

    @Published var isOn = UserDefaults.standard.object(forKey: "deckBridge") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isOn, forKey: "deckBridge")
            // 껐다 켜면 처음부터 다시 묻는다.
            refused = []
            if isOn { start() } else { stop(); UserDefaults.standard.removeObject(forKey: "deckRequirement") }
        }
    }

    weak var store: FeatureStore?
    private var observers: [Any] = []

    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var lines = LineBuffer()
        var approved = false
        init(fd: Int32) {
            self.fd = fd
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        }
    }

    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    private var lastState: [String]?
    private var lastLevels: [String: Double]?
    private var brightnessTimer: Timer?
    private var asking = false
    /// 이번 실행에서 거절한 앱은 다시 묻지 않는다.
    private var refused: Set<String> = []
    private var watchedMic: AudioDeviceID?
    private lazy var micListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.micChanged() }

    private static var socketPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPyeon/deck.sock").path
    }

    // MARK: 켜고 끄기

    func start() {
        guard isOn, listenFD < 0 else { return }
        observeState()
        let path = Self.socketPath
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        unlink(path)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 4) == 0 else {
            DebugLog.write("deck bridge failed: \(String(cString: strerror(errno)))")
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { close(fd) }
        source.resume()
        listenSource = source
    }

    func stop() {
        guard listenFD >= 0 else { return }
        listenSource?.cancel()
        listenSource = nil
        listenFD = -1
        unlink(Self.socketPath)
        clients.values.forEach(drop)
    }

    // MARK: 연결

    private func accept() {
        let fd = Darwin.accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), clients.count < 4 else { close(fd); return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let client = Client(fd: fd)
        clients[fd] = client
        client.source.setEventHandler { [weak self, weak client] in if let client { self?.read(client) } }
        client.source.setCancelHandler { close(fd) }
        client.source.resume()
        authorize(client)
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: client.fd) != nil else { return }
        client.source.cancel()
        if !clients.values.contains(where: \.approved) { watchMic(false); watchBrightness(false) }
    }

    /// 연결한 앱의 서명을 확인한다. 처음 보는 서명이면 사용자에게 묻고, 허용한 서명을 기억한다.
    private func authorize(_ client: Client) {
        guard let peer = Self.signature(of: client.fd), peer.identifier == Self.deckBundleID,
              !refused.contains(peer.requirement) else { return drop(client) }
        if UserDefaults.standard.string(forKey: "deckRequirement") == peer.requirement { return approve(client) }
        guard !asking else { return drop(client) }
        asking = true
        // 메인 큐 안에서 창을 띄우면 대답할 때까지 메인 큐(창 배치 등 다른 기능)가 멈추므로 런 루프에서 띄운다.
        // 묻는 동안에도 앱은 계속 돌기 때문에, 대답하기 전에 연결이 끊길 수 있다.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = "맥편해덱이 맥편해를 조작하도록 허용할까요?"
            alert.informativeText = "아이폰 버튼으로 창 배치, 마이크 음소거, 한/영 전환 같은 맥편해 기능을 쓸 수 있어요. "
                + "설정 › 일반에서 언제든 끌 수 있어요.\n\n위치: \(peer.path)\n서명: \(peer.signer)"
            // 다른 앱에서 입력하다 누른 Return으로 허용되지 않게, 기본 버튼은 '허용 안 함'이다.
            alert.addButton(withTitle: "허용 안 함")
            alert.addButton(withTitle: "허용")
            NSApp.activate(ignoringOtherApps: true)
            let ok = alert.runModal() == .alertSecondButtonReturn && self.isOn
            self.asking = false
            if ok {
                UserDefaults.standard.set(peer.requirement, forKey: "deckRequirement")
                if self.clients[client.fd] === client { self.approve(client) }
            } else {
                self.refused.insert(peer.requirement)
                self.drop(client)
            }
        }
    }

    private func approve(_ client: Client) {
        client.approved = true
        watchMic(true)
        watchBrightness(true)
        lastState = currentState()
        lastLevels = currentLevels()
        send(DeckReply(version: 1, actions: DeckCommand.allCases.map(\.rawValue), on: lastState, levels: lastLevels), to: client)
    }

    private static func signature(of fd: Int32) -> (identifier: String, requirement: String, path: String, signer: String)? {
        // 프로세스 번호는 재사용될 수 있어 감사 토큰으로 확인한다.
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return nil }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?, staticCode: SecStaticCode?, requirement: SecRequirement?, text: CFString?, info: CFDictionary?, url: CFURL?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let details = info as? [String: Any], let id = details[kSecCodeInfoIdentifier as String] as? String,
              // 강화된 런타임이 아니면 다른 프로그램이 코드를 끼워 넣어 서명을 빌려 쓸 수 있다.
              let flags = details[kSecCodeInfoFlags as String] as? UInt32,
              SecCodeSignatureFlags(rawValue: flags).contains(.runtime),
              SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url else { return nil }
        let certificate = (details[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        let signer = certificate.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "없음(임시 서명)"
        return (id, text as String, (url as URL).path, signer)
    }

    // MARK: 주고받기

    private func read(_ client: Client) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(client.fd, &buffer, buffer.count)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0, let lines = client.lines.append(Data(buffer[0..<n])) else { return drop(client) }
        for line in lines where clients[client.fd] === client {
            guard client.approved, let request = try? JSONDecoder().decode(DeckRequest.self, from: line) else {
                return drop(client)
            }
            send(DeckReply(id: request.id, error: run(request.run, value: request.value)), to: client)
        }
        stateChanged()
    }

    private func send(_ reply: DeckReply, to client: Client) {
        guard let data = try? JSONEncoder().encode(reply) else { return }
        let line = data + [10]
        let sent = line.withUnsafeBytes { Darwin.write(client.fd, $0.baseAddress, line.count) }
        if sent != line.count { drop(client) }
    }

    private func run(_ name: String, value: Double?) -> DeckReply.Failure? {
        guard let command = DeckCommand(rawValue: name) else { return .unknown }
        if command == .brightness {
            guard let value, (0...1).contains(value) else { return .unknown }
            Displays.shared.setAll(main: value)
            return nil
        }
        if command.needsAccessibility && !AXIsProcessTrusted() { return .permission }
        if command == .clipboardHistory && store?.isOn(.clipboardHistory) != true { return .disabled }
        // 창이 뜨거나 오래 걸리는 동작이 응답을 늦추지 않게 다음 차례에 실행한다.
        // 메인 큐가 아니라 런 루프에서 돌려야, 확인 창이나 파일 고르기 창이 떠 있는 동안에도 다른 기능이 멈추지 않는다.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            self?.perform(command)
            self?.stateChanged()
        }
        return nil
    }

    private func perform(_ command: DeckCommand) {
        if command.showsDialog && NSApp.modalWindow != nil { return NSApp.activate(ignoringOtherApps: true) }
        switch command {
        case .windowLeft, .windowRight, .windowTop, .windowBottom, .windowMaximize, .windowCenter, .windowRestore,
             .windowNextDisplay, .windowPreviousDisplay:
            if let layout = command.layout { WindowManager.apply(layout) }
        case .micMute: QuickTools.toggleMicMute()
        case .inputToggle: InputSourceSwitcher.toggle()
        case .clipboardHistory: ClipboardPanel.shared.toggle()
        case .pastePlain: ClipboardHistory.shared.pastePlainText()
        case .copyScreenText: QuickTools.copyTextFromScreen()
        case .pickColor: QuickTools.pickColor()
        case .brightness: break // 값이 필요해 run에서 바로 처리한다.
        case .brightnessUp, .brightnessDown:
            let up = command == .brightnessUp
            if let value = Displays.shared.step(up: up) {
                HUD.show("밝기 \(Int((value * 100).rounded()))%", symbol: up ? "sun.max.fill" : "sun.min.fill")
            } else {
                HUD.show("모니터를 확인하는 중이에요", symbol: "display")
            }
        case .displaySleep: DispatchQueue.global().async { QuickTools.sleepDisplays() }
        case .darkMode: QuickTools.toggleDarkMode()
        case .desktopIcons: QuickTools.setDesktopIconsHidden(!QuickTools.desktopIconsHidden)
        case .nextOutput, .nextInput:
            let input = command == .nextInput
            let name = AudioDevices.selectNext(input: input)
            HUD.show(name ?? "바꿀 장치가 없어요", symbol: input ? "mic.fill" : "hifispeaker.fill")
        case .taskManager: store?.openTaskManager()
        case .activityMonitor: KeyRouter.openActivityMonitor()
        case .ports: SettingsOpener.open?(.ports)
        case .dashboard: SettingsOpener.open?(.dashboard)
        case .keepAwake:
            let keep = KeepAwake.shared
            if keep.isOn { keep.stop() } else { keep.start(minutes: keep.choice) }
            HUD.show(keep.isOn ? "잠자기 방지 켜짐" : "잠자기 방지 꺼짐", symbol: "cup.and.saucer.fill")
        case .cleaning: CleaningMode.shared.start()
        case .quitOthers: QuickTools.quitApps(exceptFrontmost: true)
        case .quitAll: QuickTools.quitApps(exceptFrontmost: false)
        case .newTextFile: FileActions.createNewTextFile()
        case .terminalHere: FileActions.openTerminalAtFinderLocation()
        case .normalizeNames: NSApp.activate(ignoringOtherApps: true); FileActions.chooseAndNormalize()
        case .zipForWindows:
            NSApp.activate(ignoringOtherApps: true)
            if let store { FileActions.chooseAndZip(encoding: store.zipEncoding) }
        case .unzip: NSApp.activate(ignoringOtherApps: true); FileActions.chooseAndUnzip()
        case .ejectAll: QuickTools.ejectAll()
        case .emptyTrash: QuickTools.emptyTrash()
        }
    }

    // MARK: 상태

    /// 메뉴나 시스템 설정에서 바꾼 다크 모드와 잠자기 방지도 버튼에 보여 준다.
    private func observeState() {
        guard observers.isEmpty else { return }
        observers = [
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
                    self?.stateChanged()
                },
            KeepAwake.shared.$isOn.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.stateChanged() },
            Displays.shared.$brightness.dropFirst()
                .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] _ in self?.stateChanged() },
        ]
    }

    private func currentState() -> [String] {
        var on: [String] = []
        if AudioDevices.isMicMuted() { on.append(DeckCommand.micMute.rawValue) }
        if InputSourceSwitcher.isKoreanActive() { on.append(DeckCommand.inputToggle.rawValue) }
        if UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" { on.append(DeckCommand.darkMode.rawValue) }
        if QuickTools.desktopIconsHidden { on.append(DeckCommand.desktopIcons.rawValue) }
        if KeepAwake.shared.isOn { on.append(DeckCommand.keepAwake.rawValue) }
        return on
    }

    private func currentLevels() -> [String: Double] {
        Displays.shared.mainBrightness.map { [DeckCommand.brightness.rawValue: ($0 * 100).rounded() / 100] } ?? [:]
    }

    /// 밝기 키나 자동 밝기로 바뀐 값은 알림이 없어, 연결된 동안만 가끔 읽는다.
    private func watchBrightness(_ on: Bool) {
        brightnessTimer?.invalidate()
        brightnessTimer = nil
        guard on else { return }
        Displays.shared.syncBuiltin()
        let timer = Timer(timeInterval: 2, repeats: true) { _ in Displays.shared.syncBuiltin() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        brightnessTimer = timer
    }

    /// 한/영이나 마이크 상태가 바뀌었을 수 있을 때 부른다. 실제로 바뀐 때만 보낸다.
    func stateChanged() {
        let approved = clients.values.filter(\.approved)
        guard !approved.isEmpty else { return }
        let now = currentState(), levels = currentLevels()
        guard now != lastState || levels != lastLevels else { return }
        lastState = now
        lastLevels = levels
        approved.forEach { send(DeckReply(on: now, levels: levels), to: $0) }
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// 다른 앱이나 제어 센터에서 바꾼 음소거도 알아챈다. 연결된 동안만 지켜본다.
    private func watchMic(_ on: Bool) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var input = Self.address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
        var mute = Self.address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeInput)
        if let watchedMic {
            AudioObjectRemovePropertyListenerBlock(system, &input, .main, micListener)
            AudioObjectRemovePropertyListenerBlock(watchedMic, &mute, .main, micListener)
            self.watchedMic = nil
        }
        guard on else { return }
        let mic = AudioDevices.defaultDevice(input: true)
        watchedMic = mic
        AudioObjectAddPropertyListenerBlock(system, &input, .main, micListener)
        AudioObjectAddPropertyListenerBlock(mic, &mute, .main, micListener)
    }

    private func micChanged() {
        if AudioDevices.defaultDevice(input: true) != watchedMic { watchMic(true) }
        stateChanged()
    }
}
