import AppKit
import ApplicationServices
import Carbon
import IOKit.pwr_mgt
import MacPyeonCore
import ServiceManagement

/// 켜진 기능 목록을 실제 시스템 동작으로 옮긴다.
final class AppController {
    let store = FeatureStore()
    private let router = KeyRouter()
    private lazy var tap = EventTap { [router] type, event in router.handle(type: type, event: event) }
    private var watcher: FolderWatcher?
    private var permissionTimer: Timer?
    let services = ServiceProvider()
    let readout = StatsReadout()
    private let alerts = SystemAlerts()
    var onOpenDashboard: (() -> Void)?

    /// 겹침을 살피는 앱(AltTab 등) 중 지금 실행 중인 것. 매번 전체 목록을 물으면 앱마다 시스템에 따로 물어 무거워서,
    /// 실행 목록이 바뀔 때(KVO)만 다시 본다. AltTab처럼 Dock에 안 뜨는 앱도 이 목록에는 잡힌다.
    private var runningBundleIDs = Set<String>()
    private var runningAppsObservation: NSKeyValueObservation?

    private func watchRunningApps() {
        runningBundleIDs = Self.runningWatchedApps()
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new, .old]) { [weak self] _, change in
            let touched = (change.newValue ?? []) + (change.oldValue ?? [])
            // 감시 대상과 상관없는 앱이 켜지고 꺼질 때는 아무것도 하지 않는다.
            // (꺼진 앱은 번들 ID를 못 읽을 수 있어서, 읽히지 않으면 일단 다시 본다.)
            guard touched.contains(where: { $0.bundleIdentifier.map(Conflicts.watchedBundleIDs.contains) ?? true }) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let now = Self.runningWatchedApps()
                guard now != self.runningBundleIDs else { return }
                self.runningBundleIDs = now
                self.appsChanged()
            }
        }
    }

    private static func runningWatchedApps() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)).intersection(Conflicts.watchedBundleIDs)
    }

    private func appsChanged() {
        checkConflicts()
        if store.isOn(.windowSwitcher) { syncCommandTab() }
    }

    func start() {
        watchRunningApps()
        store.onChange = { [weak self] old, new in self?.featuresChanged(from: old, to: new, initial: false) }
        store.onOptionsChange = { [weak self] in self?.syncRouter() }
        store.onLaunchAtLoginChange = { [weak self] on in self?.setLaunchAtLogin(on) }
        store.onRequestAccessibility = { [weak self] in self?.requestAccessibility(prompt: true) }
        router.onNewTextFile = { FileActions.createNewTextFile() }
        router.onClipboardHistory = { ClipboardPanel.shared.toggle() }
        router.onTaskManager = { [store] in store.openTaskManager() }
        ClipboardHistory.shared.onRewrite = { [router] old, new in router.clipboardRewritten(from: old, to: new) }
        CleaningMode.shared.onChange = { [weak self] on in
            guard let self else { return }
            self.router.lockKeyboard = on
            self.updateTap()
        }
        services.zipEncoding = { [store] in store.zipEncoding }

        // 메뉴를 열었을 때 바로 최근 수치를 보여 주도록 가벼운 값(CPU·메모리·네트워크)만 5초마다 잰다.
        SystemMonitor.shared.use("app", true, needs: [.cpu, .memory, .network], every: 5)
        InputSourceSwitcher.remember()
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main) { _ in
                InputSourceSwitcher.remember()
                PerAppInputSource.sourceChanged()
                InputSourceIndicator.sourceChanged()
                DeckBridge.shared.stateChanged()
            }

        if store.isFirstLaunch {
            store.markLaunched()
            store.showWelcome = true
            // 설치하면 바로 추천 설정이 적용되게 한다. 로그인 시 자동 실행도 켠다.
            store.applyRecommended()
            setLaunchAtLogin(true)
        } else {
            featuresChanged(from: [], to: store.enabled, initial: true)
            // 이 macOS에서 필요 없는 기능이 켜져 있으면 끈다(예: 시스템이 이미 하는 한/영 표시).
            let unavailable = store.enabled.intersection(FeatureCatalog.unavailableHere)
            if !unavailable.isEmpty { store.replace(with: store.enabled.subtracting(unavailable)) }
            // 업데이트로 새로 생긴 추천 기능은 한 번 켜 준다(사용자가 이미 본 기능은 건드리지 않음).
            var added = store.newlyRecommendedFeatures().subtracting(store.enabled)
            // AltTab을 쓰는 사람에게는 ⌘Tab을 가로채지 않는다.
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: Conflicts.altTabBundleID) != nil {
                added.remove(.windowSwitcher)
            }
            if !added.isEmpty {
                DebugLog.write("new recommended features enabled: \(added.map(\.rawValue).sorted())")
                store.replace(with: store.enabled.union(added))
            }
        }
        store.markAllFeaturesKnown()
        store.launchAtLogin = SMAppService.mainApp.status == .enabled
        resetStaleAccessibilityAfterUpdate()
        requestAccessibility(prompt: store.needsAccessibility)
        startWatchdog()
        AudioDevices.migrateMutedVolume()
        DeckBridge.shared.store = store
        DeckBridge.shared.start()
    }

    func stop() {
        DeckBridge.shared.stop()
        CapsLockRemap.set(false)
        AudioDevices.restoreMicIfMutedByVolume()
        KeepAwake.shared.stop()
        Displays.shared.resetSoftware()
        tap.stop()
        NativeCommandTab.set(takenOver: false)
        watcher?.stop()
    }

    // MARK: 기능 적용

    private func featuresChanged(from old: Set<FeatureID>, to new: Set<FeatureID>, initial: Bool) {
        var restarts = Set<RestartTarget>()
        for info in FeatureCatalog.all where info.kind == .defaults {
            let wasOn = old.contains(info.id), isOn = new.contains(info.id)
            for tweak in DefaultsTweaks.tweaks(for: info.id) {
                if isOn && (initial || !wasOn) {
                    if DefaultsApplier.apply(tweak), let r = tweak.restart { restarts.insert(r) }
                } else if !isOn && wasOn {
                    if DefaultsApplier.revert(tweak), let r = tweak.restart { restarts.insert(r) }
                }
            }
        }
        if !restarts.isEmpty { DefaultsApplier.restart(restarts) }

        let keyBindingIDs = FeatureCatalog.all.filter { $0.kind == .keyBinding }.map(\.id)
        if initial || keyBindingIDs.contains(where: { old.contains($0) != new.contains($0) }) {
            KeyBindingFile.sync(enabled: new)
        }

        // Caps Lock → F18 리매핑은 F18을 받아 줄 키보드 장치가 돌 때만 건다(아니면 Caps Lock이 먹통이 된다).
        if initial { CapsLockRemap.reconcile() }

        if new.contains(.nfcFilenames) {
            if watcher == nil {
                let w = FolderWatcher()
                watcher = w
                w.start()
            }
        } else {
            watcher?.stop()
            watcher = nil
        }

        checkConflicts()
        readout.set(new.contains(.menuBarStats))
        alerts.set(new.contains(.systemAlerts))
        ClipboardHistory.shared.update(record: new.contains(.clipboardHistory), clean: new.contains(.cleanURLs),
                                       nfc: new.contains(.clipboardNFC))
        InputSourceIndicator.enabled = new.contains(.inputSourceIndicator)
        PerAppInputSource.set(new.contains(.perAppInputSource))

        syncRouter()
        if !initial && store.needsAccessibility && !store.accessibilityGranted {
            requestAccessibility(prompt: true)
        }
    }

    /// AltTab이 돌고 있으면 ⌘Tab은 그 앱에 양보한다(둘이 같이 가로채면 엉킨다).
    private var switcherYields = false

    /// AltTab이 ⌘를 누르는 단축키로 설정돼 있으면(그 앱이 기본 ⌘Tab을 꺼 둔다) 양보할 때 기본 ⌘Tab을 켜지 않는다.
    private static func altTabUsesCommand() -> Bool {
        guard let d = UserDefaults(suiteName: Conflicts.altTabBundleID) else { return false }
        return ["holdShortcut", "holdShortcut2", "holdShortcut3"].contains { d.string(forKey: $0)?.contains("⌘") == true }
    }

    /// 창 전환을 켰고 키보드 탭이 실제로 키를 받을 때만 기본 ⌘Tab을 끈다.
    /// 권한이 없거나, 탭이 멈췄거나, 비밀번호 칸 등 '보안 입력' 중(탭에 키가 오지 않음)이면 기본 ⌘Tab을 켜 둔다.
    private func syncCommandTab() {
        let on = store.isOn(.windowSwitcher)
        let yields = on && runningBundleIDs.contains(Conflicts.altTabBundleID)
        if yields != switcherYields {
            switcherYields = yields
            router.rules.enabled = yields ? store.enabled.subtracting([.windowSwitcher]) : store.enabled
            checkConflicts()
        }
        let want = on && !yields && NativeCommandTab.canTakeOver && AXIsProcessTrusted() && tap.isHealthy
            && !IsSecureEventInputEnabled()
        NativeCommandTab.set(takenOver: want, restoreNative: !(yields && Self.altTabUsesCommand()))
        if on && commandTabTimer == nil {
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.syncCommandTab() }
            t.tolerance = 0.1
            RunLoop.main.add(t, forMode: .common)
            commandTabTimer = t
        } else if !on, let t = commandTabTimer {
            t.invalidate()
            commandTabTimer = nil
        }
    }
    private var commandTabTimer: Timer?

    private func syncRouter() {
        router.rules.enabled = switcherYields ? store.enabled.subtracting([.windowSwitcher]) : store.enabled
        router.scroll = ScrollOptions(enabled: store.enabled, linesPerNotch: store.linesPerNotch)
        readout.items = store.statItems
        if router.tapDetector.choice != store.hangulKey {
            router.tapDetector = ModifierTapDetector(choice: store.hangulKey)
        }
        updateTap()
    }

    private var tapRetryTimer: Timer?
    private var tapFailures = 0

    private func updateTap() {
        let wanted = store.needsAccessibility || CleaningMode.shared.isOn
        // 권한 여부는 매번 다시 확인한다(설정에서 껐다 켰을 수 있음).
        store.accessibilityGranted = AXIsProcessTrusted()
        if wanted && store.accessibilityGranted {
            if tap.isRunning || tap.start() {
                tapFailures = 0
                tapRetryTimer?.invalidate()
                tapRetryTimer = nil
                store.tapStatus = .running
                CapsLockRemap.set(store.isOn(.capsLockHangul))
                DebugLog.write("event tap running")
            } else {
                // 권한을 막 허용한 직후에는 탭 생성이 실패할 때가 있다. 잠시 뒤 다시 시도한다.
                tapFailures += 1
                store.tapStatus = tapFailures >= 3 ? .needsRestart : .starting
                DebugLog.write("event tap failed (\(tapFailures))")
                if tapRetryTimer == nil {
                    tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                        self?.updateTap()
                    }
                }
            }
        } else if wanted {
            CapsLockRemap.set(false)
            store.tapStatus = .needsPermission
        } else {
            tap.stop()
            CapsLockRemap.set(false)
            tapRetryTimer?.invalidate()
            tapRetryTimer = nil
            store.tapStatus = .off
        }
        syncCommandTab()
        writeStatus("updateTap")
    }

    // MARK: 안정화

    private var watchdog: Timer?
    private var watchdogTicks = 0

    /// 3초마다: 시스템이 꺼 버린 키보드·마우스 탭을 다시 켜고, 권한이 사라졌는지 본다.
    /// 30초마다: 다른 앱 설정이 바뀌어 기능이 겹치는지 확인한다(앱 실행·종료 때는 알림으로 바로 확인).
    private func startWatchdog() {
        checkConflicts()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watchdogTicks += 1
            if self.tap.reviveIfNeeded() {
                DebugLog.write("event tap was disabled by the system, re-enabled")
                self.writeStatus("revived")
            }
            let trusted = AXIsProcessTrusted()
            if trusted != self.store.accessibilityGranted || (trusted && self.store.needsAccessibility && !self.tap.isRunning) {
                self.updateTap()
            }
            if self.watchdogTicks % 10 == 0 {
                self.checkConflicts()
                self.writeStatus("watchdog")
            }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    private func checkConflicts() {
        let running = runningBundleIDs
        let found = Conflicts.find(
            enabled: store.enabled,
            readBool: { domain, key in
                (CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? NSNumber)?.boolValue
            },
            isRunning: { running.contains($0) })
        if found != store.conflicts { store.conflicts = found }
    }

    /// 진단용: 현재 상태를 파일에 남긴다. (~/Library/Application Support/MacPyeon/status.txt)
    private func writeStatus(_ note: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPyeon", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = """
        pid=\(ProcessInfo.processInfo.processIdentifier)
        axTrusted=\(AXIsProcessTrusted())
        needsAccessibility=\(store.needsAccessibility)
        tapRunning=\(tap.isRunning)
        tapStatus=\(store.tapStatus)
        failures=\(tapFailures)
        conflicts=\(store.conflicts.map { "\($0.appName):\($0.feature.rawValue)" })
        displays=\(Displays.shared.list.map { "\($0.name)=\(Displays.shared.methods[$0.id].map { "\($0)" } ?? "?"):\(Int((Displays.shared.brightness[$0.id] ?? -1) * 100))%" })
        """
        // 평소(감시 주기)에는 내용이 그대로면 5분에 한 번만 쓴다(디스크를 쓸데없이 깨우지 않게).
        let now = ProcessInfo.processInfo.systemUptime
        if note == "watchdog", body == lastStatusBody, now - lastStatusWrite < 300 { return }
        lastStatusBody = body
        lastStatusWrite = now
        let text = "time=\(Date())\n" + body + "\nnote=\(note)"
        try? text.write(to: dir.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
    }
    private var lastStatusBody = ""
    private var lastStatusWrite: TimeInterval = -.infinity

    /// 앱을 다시 실행한다(권한을 허용했는데 키보드 기능이 안 켜질 때).
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 경로를 셸 문자열에 끼워 넣지 않고 인자($0)로 넘긴다.
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: 권한

    /// 시스템 권한 요청 창은 실행할 때마다 한 번만 띄운다(설정 화면의 버튼은 시스템 설정을 직접 연다).
    private var didPrompt = false

    /// 배포판은 버전마다 서명이 달라서, 업데이트하면 손쉬운 사용 목록의 예전 항목이 켜져 있어도 동작하지 않는다.
    /// 업데이트 직후 권한이 없으면 그 항목을 지워, 바로 이어지는 권한 요청이 새 항목으로 뜨게 한다.
    /// (brew 설치 단계는 샌드박스라 tccutil을 쓸 수 없어 앱이 직접 한다.)
    private func resetStaleAccessibilityAfterUpdate() {
        guard Updater.shared.versionChangedThisLaunch, store.needsAccessibility, !AXIsProcessTrusted(),
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", "Accessibility", bundleID]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            DebugLog.write("reset stale accessibility entry after update: status \(p.terminationStatus)")
        } catch {
            DebugLog.write("tccutil failed: \(error)")
        }
    }

    func requestAccessibility(prompt: Bool) {
        let showPrompt = prompt && !didPrompt
        if showPrompt { didPrompt = true }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: showPrompt] as CFDictionary
        store.accessibilityGranted = AXIsProcessTrustedWithOptions(options)
        updateTap()
        guard !store.accessibilityGranted, permissionTimer == nil else { return }
        // 허용할 때까지 기다렸다가 자동으로 켠다.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.writeStatus("poll")
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.permissionTimer = nil
                self.store.accessibilityGranted = true
                self.updateTap()
            }
        }
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: 로그인 시 실행

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("로그인 항목 변경 실패: \(error)")
        }
        store.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 전부 되돌리기 (삭제용)

    static func resetEverything() {
        let saved = UserDefaults.standard.stringArray(forKey: FeatureStore.Keys.enabled) ?? []
        let enabled = Set(saved.compactMap(FeatureID.init(rawValue:)))
        var restarts = Set<RestartTarget>()
        for id in FeatureID.allCases {
            for tweak in DefaultsTweaks.tweaks(for: id) {
                if DefaultsApplier.revert(tweak), let r = tweak.restart { restarts.insert(r) }
            }
        }
        if !restarts.isEmpty { DefaultsApplier.restart(restarts) }
        if !enabled.isEmpty || UserDefaults.standard.stringArray(forKey: "keyBinding.managedKeys") != nil {
            KeyBindingFile.sync(enabled: [])
        }
        CapsLockRemap.set(false)
        NativeCommandTab.restoreAndClearMarker()
        AudioDevices.restoreMicIfMutedByVolume()
        if QuickTools.desktopIconsHidden { QuickTools.setDesktopIconsHidden(false) }
        try? SMAppService.mainApp.unregister()
        UserDefaults.standard.set([String](), forKey: FeatureStore.Keys.enabled)
        print("맥편해: 바꾼 설정을 모두 원래대로 돌렸어요.")
    }
}

/// 잠자기 방지.
final class Caffeine {
    private var assertion: IOPMAssertionID = 0
    private(set) var isOn = false

    func set(_ on: Bool) {
        guard on != isOn else { return }
        if on {
            let ok = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "맥편해 잠자기 방지" as CFString,
                &assertion)
            isOn = ok == kIOReturnSuccess
        } else {
            IOPMAssertionRelease(assertion)
            isOn = false
        }
    }
}

/// 진단 기록: ~/Library/Application Support/MacPyeon/debug.log (최근 200줄만 유지)
enum DebugLog {
    private static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPyeon", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("debug.log")
    }()

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 200 { lines = Array(lines.suffix(200)) }
        try? (lines.joined(separator: "\n") + line).write(to: url, atomically: true, encoding: .utf8)
    }
}
