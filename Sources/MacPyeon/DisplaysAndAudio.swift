import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import IOKit
import MacPyeonCore

// MARK: - 디스플레이

struct DisplayInfo: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    let isMain: Bool
    let pixelWidth: Int
    let pixelHeight: Int
    let pointWidth: Int
    let pointHeight: Int
    let refreshRate: Double
    let scale: CGFloat

    var resolutionText: String { "\(pixelWidth) × \(pixelHeight)" }
    var looksLikeText: String { "\(pointWidth) × \(pointHeight)" + (scale > 1 ? " (HiDPI)" : "") }
}

/// 밝기를 바꾸는 방법.
enum BrightnessMethod: Equatable {
    /// 내장 화면: macOS 밝기 기능
    case builtin
    /// 외장 모니터: 케이블로 모니터 자체 밝기를 바꿈(DDC/CI)
    case ddc
    /// DDC를 지원하지 않는 모니터: 화면 위에 반투명 검은 막을 덮음
    case software
    case checking

    var title: String {
        switch self {
        case .builtin: return "내장 화면 밝기"
        case .ddc: return "모니터 밝기 (DDC)"
        case .software: return "화면 덮개로 어둡게 (모니터가 DDC 미지원)"
        case .checking: return "확인 중…"
        }
    }
}

/// 연결된 모니터 목록과 밝기 조절.
final class Displays: ObservableObject {
    static let shared = Displays()

    @Published private(set) var list: [DisplayInfo] = []
    /// 0...1 (1 = 가장 밝게)
    @Published private(set) var brightness: [CGDirectDisplayID: Double] = [:]
    @Published private(set) var methods: [CGDirectDisplayID: BrightnessMethod] = [:]

    private let ddcQueue = DispatchQueue(label: "macpyeon.ddc", qos: .userInitiated)
    private var ddcServices: [CGDirectDisplayID: CFTypeRef] = [:]
    private var ddcMax: [CGDirectDisplayID: UInt16] = [:]
    private var pendingDDC: [CGDirectDisplayID: Double] = [:]
    private var ddcBusy = false
    /// 한 번 보낸 값. 일부 모니터는 명령을 놓쳐서, 더 바뀌지 않으면 한 번 더 보낸다.
    private var unconfirmedDDC: [CGDirectDisplayID: Double] = [:]
    private var overlays: [CGDirectDisplayID: NSWindow] = [:]

    private init() {
        refresh()
        // 모니터를 다시 꽂거나 클램쉘을 바꾸면 예전 DDC 통로가 죽는다. 연결이 자리 잡을 시간을 두고 다시 확인한다.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh(); self?.scheduleReprobe(after: 1.5, fresh: true) }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleReprobe(after: 2, fresh: true)
            }
        }
    }

    private var reprobeWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var probing = false
    private var probeAgain = false
    /// DDC였는데 응답이 없어 다시 기다리는 모니터와 지금까지 기다린 횟수.
    private var ddcRetries: [CGDirectDisplayID: Int] = [:]
    /// 깨어나는 데 오래 걸리는 모니터를 위해 점점 길게 기다린다(합쳐서 약 50초).
    private static let retryDelays: [TimeInterval] = [3, 6, 12, 30]

    /// 외장 모니터 전부의 DDC를 다시 확인한다(짧은 시간에 여러 번 불려도 한 번만).
    /// fresh(깨어남·연결 변경)면 기다린 횟수를 처음부터 다시 센다.
    private func scheduleReprobe(after delay: TimeInterval, fresh: Bool = false) {
        reprobeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if fresh { self.ddcRetries.removeAll(); self.retryWork?.cancel() }
            self.detectMethods(reprobe: true)
        }
        reprobeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 응답 없는 DDC 모니터를 다시 보는 예약. 다른 재확인 예약에 취소되지 않게 따로 둔다.
    private func scheduleRetry(after delay: TimeInterval) {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.detectMethods(reprobe: true) }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 목록

    func refresh() {
        list = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(number.uint32Value)
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayInfo(
                id: id,
                name: screen.localizedName,
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isMain: CGDisplayIsMain(id) != 0,
                pixelWidth: mode?.pixelWidth ?? Int(screen.frame.width * screen.backingScaleFactor),
                pixelHeight: mode?.pixelHeight ?? Int(screen.frame.height * screen.backingScaleFactor),
                pointWidth: Int(screen.frame.width),
                pointHeight: Int(screen.frame.height),
                refreshRate: mode?.refreshRate ?? 0,
                scale: screen.backingScaleFactor)
        }
        // 빠진 모니터의 덮개는 치운다.
        let ids = Set(list.map(\.id))
        for (id, w) in overlays where !ids.contains(id) { w.orderOut(nil); overlays[id] = nil }
        for (id, w) in overlays { positionOverlay(w, for: id) }
        detectMethods()
        syncBuiltin()
        syncDDC()
    }

    /// 내장 화면 밝기는 밝기 키·자동 밝기·제어 센터로도 바뀐다. 화면에 보일 때마다 실제 값을 다시 읽는다.
    func syncBuiltin() {
        for d in list where d.isBuiltin && methods[d.id] == .builtin {
            guard let v = BuiltinBrightness.get(d.id) else { continue }
            if abs((brightness[d.id] ?? -1) - v) > 0.005 { brightness[d.id] = v }
        }
    }

    /// 모니터 버튼(OSD)으로 바꾼 밝기도 맞추려고 DDC 모니터의 실제 값을 읽는다. 쓰는 중이거나 확인 중이면 건너뛴다.
    private func syncDDC() {
        let targets = ddcServices.filter { methods[$0.key] == .ddc && pendingDDC[$0.key] == nil }
        guard !targets.isEmpty, !ddcBusy, !probing else { return }
        ddcBusy = true
        ddcQueue.async { [weak self] in
            var values: [CGDirectDisplayID: (current: UInt16, max: UInt16)] = [:]
            for (id, service) in targets {
                if let r = DDCServices.read(service, vcp: DDC.brightness) { values[id] = r }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.ddcBusy = false
                for (id, r) in values where self.methods[id] == .ddc && self.pendingDDC[id] == nil {
                    self.ddcMax[id] = r.max
                    self.brightness[id] = Double(r.current) / Double(r.max)
                }
                // 못 읽은 모니터는 값을 그대로 둔다(통로가 죽었으면 쓰기 실패나 깨어남·연결 변경 때 다시 찾는다).
                self.flushDDC()
            }
        }
    }

    /// 모니터마다 밝기 조절 방법을 정하고 지금 밝기를 읽는다. DDC 응답은 느려서 백그라운드에서 한다.
    /// reprobe면 이미 정한 외장 모니터도 DDC 통로를 새로 찾는다(화면은 결과가 나올 때까지 그대로 둔다).
    private func detectMethods(reprobe: Bool = false) {
        if probing { probeAgain = true; return }
        for d in list where methods[d.id] == nil || methods[d.id] == .checking {
            if d.isBuiltin, let value = BuiltinBrightness.get(d.id) {
                methods[d.id] = .builtin
                brightness[d.id] = value
            } else if d.isBuiltin {
                methods[d.id] = .software
                brightness[d.id] = brightness[d.id] ?? 1
            } else {
                methods[d.id] = .checking
            }
        }
        let externals = list.filter { !$0.isBuiltin && (reprobe || methods[$0.id] == .checking) }
        guard !externals.isEmpty else { return }
        probing = true
        ddcQueue.async { [weak self] in
            let services = DDCServices.byDisplay(externals.map(\.id))
            var found: [CGDirectDisplayID: (CFTypeRef, UInt16, UInt16)] = [:]
            for (id, service) in services {
                if let r = DDCServices.read(service, vcp: DDC.brightness) { found[id] = (service, r.current, r.max) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.probing = false
                var retryDelay: TimeInterval?
                for d in externals {
                    let was = self.methods[d.id]
                    if let (service, current, maxValue) = found[d.id] {
                        self.ddcServices[d.id] = service
                        self.ddcMax[d.id] = maxValue
                        self.ddcRetries[d.id] = nil
                        if was == .software { self.removeOverlay(d.id) }
                        self.methods[d.id] = .ddc
                        // 끌고 있는 슬라이더 값은 덮어쓰지 않는다(곧 그 값이 모니터로 간다).
                        if was != .ddc || (self.pendingDDC[d.id] == nil && !self.ddcBusy) {
                            self.brightness[d.id] = Double(current) / Double(maxValue)
                        }
                    } else if was == .ddc, self.ddcRetries[d.id, default: 0] < Self.retryDelays.count {
                        // 깨어난 직후라 아직 응답이 없을 수 있다. 조금 뒤 다시 본다.
                        let n = self.ddcRetries[d.id, default: 0]
                        self.ddcRetries[d.id] = n + 1
                        retryDelay = min(retryDelay ?? .infinity, Self.retryDelays[n])
                    } else {
                        if was == .ddc {
                            // 모니터 자체 밝기는 그대로이니 덮개 기준으로는 100%에서 시작한다.
                            self.brightness[d.id] = 1
                            self.pendingDDC[d.id] = nil
                        } else {
                            self.brightness[d.id] = self.brightness[d.id] ?? 1
                        }
                        self.ddcServices[d.id] = nil
                        self.ddcMax[d.id] = nil
                        self.ddcRetries[d.id] = nil
                        self.methods[d.id] = .software
                    }
                }
                let ids = Set(self.list.map(\.id))
                for id in self.ddcServices.keys where !ids.contains(id) { self.ddcServices[id] = nil; self.ddcMax[id] = nil }
                for id in self.ddcRetries.keys where !ids.contains(id) { self.ddcRetries[id] = nil }
                if self.probeAgain { self.probeAgain = false; self.detectMethods(reprobe: true) }
                if let retryDelay { self.scheduleRetry(after: retryDelay) }
            }
        }
    }

    // MARK: 밝기

    func setBrightness(_ value: Double, for id: CGDirectDisplayID) {
        let v = min(max(value, 0), 1)
        brightness[id] = v
        switch methods[id] ?? .software {
        case .builtin:
            BuiltinBrightness.set(id, v)
        case .ddc:
            pendingDDC[id] = v
            flushDDC()
        case .software, .checking:
            setOverlay(id, brightness: v)
        }
    }

    /// 모든 화면을 한 단계(10%)씩 밝게 또는 어둡게. 주 화면의 새 밝기를 돌려준다.
    /// 화면이 완전히 꺼져 보이지 않게 5%에서 멈춘다. 조절 방법을 아직 확인하는 중인 모니터는 건너뛴다.
    func step(up: Bool) -> Double? {
        syncBuiltin()
        var main: Double?
        for d in list {
            guard let method = methods[d.id], method != .checking, let now = brightness[d.id] else { continue }
            let next = BrightnessStep.next(from: now, up: up)
            setBrightness(next, for: d.id)
            if main == nil || d.isMain { main = next }
        }
        return main
    }

    /// 주 화면의 밝기. 조절 방법을 확인하는 중이면 nil.
    var mainBrightness: Double? {
        let ready = list.filter { methods[$0.id] != nil && methods[$0.id] != .checking }
        return (ready.first(where: \.isMain) ?? ready.first).flatMap { brightness[$0.id] }
    }

    /// 주 화면을 이 값으로 바꾸고, 다른 화면도 같은 만큼 함께 움직인다. 화면이 꺼져 보이지 않게 5%에서 멈춘다.
    func setAll(main value: Double) {
        guard let now = mainBrightness else { return }
        let change = max(BrightnessStep.minimum, value) - now
        for d in list {
            guard let method = methods[d.id], method != .checking, let old = brightness[d.id] else { continue }
            setBrightness(max(BrightnessStep.minimum, old + change), for: d.id)
        }
    }

    /// 슬라이더를 끌 때 DDC 명령이 쌓이지 않게 마지막 값만 보낸다(모니터는 초당 몇 번만 받을 수 있음).
    private func flushDDC() {
        guard !ddcBusy else { return }
        // 통로가 없는(덮개로 바뀐) 모니터의 값은 버리고, 보낼 수 있는 것을 찾는다.
        var next: (CGDirectDisplayID, Double, CFTypeRef, UInt16)?
        while next == nil, let (id, value) = pendingDDC.first {
            pendingDDC[id] = nil
            if let service = ddcServices[id], let maxValue = ddcMax[id] { next = (id, value, service, maxValue) }
        }
        let confirming = next == nil
        while next == nil, let (id, value) = unconfirmedDDC.first {
            unconfirmedDDC[id] = nil
            if let service = ddcServices[id], let maxValue = ddcMax[id] { next = (id, value, service, maxValue) }
        }
        guard let (id, value, service, maxValue) = next else { return }
        unconfirmedDDC[id] = confirming ? nil : value
        ddcBusy = true
        ddcQueue.async { [weak self] in
            let ok = DDCServices.write(service, vcp: DDC.brightness, value: UInt16((value * Double(maxValue)).rounded()))
            usleep(30_000)
            DispatchQueue.main.async {
                self?.ddcBusy = false
                // 통로가 죽었으면(모니터 재연결 등) 새로 찾는다. 이미 응답을 기다리는 중이면 그 예약에 맡긴다.
                if !ok, confirming, self?.ddcRetries[id] == nil { self?.scheduleReprobe(after: 0.2) }
                self?.flushDDC()
            }
        }
    }

    /// 덮개(소프트웨어 밝기)는 앱을 끄면 사라진다.
    func resetSoftware() {
        overlays.values.forEach { $0.orderOut(nil) }
        overlays.removeAll()
        for (id, m) in methods where m == .software { brightness[id] = 1 }
    }

    private func removeOverlay(_ id: CGDirectDisplayID) {
        overlays[id]?.orderOut(nil)
        overlays[id] = nil
    }

    private func setOverlay(_ id: CGDirectDisplayID, brightness v: Double) {
        // 완전히 까맣게 되지 않도록 최대 90%까지만 덮는다.
        let alpha = (1 - v) * 0.9
        if alpha < 0.01 {
            overlays[id]?.orderOut(nil)
            overlays[id] = nil
            return
        }
        let w = overlays[id] ?? {
            let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .black
            w.ignoresMouseEvents = true
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.sharingType = .none   // 스크린샷·화면 공유에는 덮개가 찍히지 않게
            w.hasShadow = false
            return w
        }()
        overlays[id] = w
        positionOverlay(w, for: id)
        w.alphaValue = alpha
        w.orderFrontRegardless()
    }

    private func positionOverlay(_ w: NSWindow, for id: CGDirectDisplayID) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }) else { return }
        w.setFrame(screen.frame, display: true)
    }
}

/// 내장 화면 밝기(macOS DisplayServices).
enum BuiltinBrightness {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn: GetFn? = dlsym(handle, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn: SetFn? = dlsym(handle, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetFn.self) }

    static func get(_ id: CGDirectDisplayID) -> Double? {
        guard let getFn else { return nil }
        var value: Float = 0
        return getFn(id, &value) == 0 ? Double(value) : nil
    }

    static func set(_ id: CGDirectDisplayID, _ value: Double) {
        _ = setFn?(id, Float(value))
    }
}

/// 외장 모니터의 DDC 통로(Apple Silicon: IOAVService).
enum DDCServices {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private static let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let create: CreateFn? = dlsym(io, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateFn.self) }
    private static let writeI2C: I2CFn? = dlsym(io, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: I2CFn.self) }
    private static let readI2C: I2CFn? = dlsym(io, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: I2CFn.self) }

    /// 레지스트리를 순서대로 돌며 외장 화면(EDID)과 바로 뒤의 DDC 통로를 짝짓고, 제조사·모델 번호로 모니터에 연결한다.
    static func byDisplay(_ displays: [CGDirectDisplayID]) -> [CGDirectDisplayID: CFTypeRef] {
        guard let create else { return [:] }
        var found: [(vendor: UInt32, model: UInt32, service: CFTypeRef)] = []
        var iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS
        else { return [:] }
        defer { IOObjectRelease(iterator) }
        var lastUUID: String?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var buf = [CChar](repeating: 0, count: 128)
            IOObjectGetClass(entry, &buf)
            let cls = String(cString: buf)
            if cls == "IOMobileFramebufferShim" || cls == "AppleCLCD2" {
                lastUUID = IORegistryEntryCreateCFProperty(entry, "EDID UUID" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            } else if cls == "DCPAVServiceProxy" {
                let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                guard location == "External", let uuid = lastUUID,
                      let ids = DDC.vendorAndModel(fromEDIDUUID: uuid),
                      let service = create(kCFAllocatorDefault, entry)?.takeRetainedValue() else { continue }
                found.append((ids.vendor, ids.model, service))
                lastUUID = nil
            }
        }
        var result: [CGDirectDisplayID: CFTypeRef] = [:]
        for id in displays {
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
            if let i = found.firstIndex(where: { $0.vendor == vendor && $0.model == model }) {
                result[id] = found.remove(at: i).service
            }
        }
        return result
    }

    static func read(_ service: CFTypeRef, vcp: UInt8) -> (current: UInt16, max: UInt16)? {
        guard let writeI2C, let readI2C else { return nil }
        for _ in 0..<3 {
            var request = DDC.getPacket(vcp)
            _ = request.withUnsafeMutableBytes { writeI2C(service, 0x37, 0x51, $0.baseAddress!, UInt32($0.count)) }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 12)
            let rc = reply.withUnsafeMutableBytes { readI2C(service, 0x37, 0x51, $0.baseAddress!, UInt32($0.count)) }
            if rc == kIOReturnSuccess, let r = DDC.parseReply(reply, vcp: vcp) { return r }
            usleep(40_000)
        }
        return nil
    }

    /// 전달되면 true.
    @discardableResult
    static func write(_ service: CFTypeRef, vcp: UInt8, value: UInt16) -> Bool {
        guard let writeI2C else { return false }
        var packet = DDC.setPacket(vcp, value: value)
        let rc = packet.withUnsafeMutableBytes { writeI2C(service, 0x37, 0x51, $0.baseAddress!, UInt32($0.count)) }
        usleep(20_000)
        return rc == kIOReturnSuccess
    }
}

// MARK: - 사운드 장치

struct AudioDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
    let hasOutput: Bool
    let hasInput: Bool
}

enum AudioDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func all() -> [AudioDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let out = channels(id, kAudioDevicePropertyScopeOutput) > 0
            let inp = channels(id, kAudioDevicePropertyScopeInput) > 0
            guard out || inp else { return nil }
            return AudioDevice(id: id, name: name(id) ?? "알 수 없는 장치", hasOutput: out, hasInput: inp)
        }
    }

    private static func name(_ id: AudioDeviceID) -> String? {
        var addr = address(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    static func setDefault(_ id: AudioDeviceID, input: Bool) {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var value = id
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                   UInt32(MemoryLayout<AudioDeviceID>.size), &value)
        if !input {
            // 알림음 출력도 같이 바꾼다.
            var sys = address(kAudioHardwarePropertyDefaultSystemOutputDevice)
            AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &sys, 0, nil,
                                       UInt32(MemoryLayout<AudioDeviceID>.size), &value)
        }
    }

    /// 목록의 다음 장치로 바꾸고 이름을 돌려준다. 바꿀 장치가 없으면 nil.
    static func selectNext(input: Bool) -> String? {
        let devices = all().filter { input ? $0.hasInput : $0.hasOutput }
        guard devices.count > 1 else { return nil }
        let current = devices.firstIndex { $0.id == defaultDevice(input: input) } ?? -1
        let next = devices[(current + 1) % devices.count]
        setDefault(next.id, input: input)
        return next.name
    }

    // MARK: 출력 볼륨

    static func outputVolume() -> Double? {
        let id = defaultDevice(input: false)
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioHardwareServiceGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return Double(value)
    }

    static func setOutputVolume(_ v: Double) {
        let id = defaultDevice(input: false)
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var value = Float32(min(max(v, 0), 1))
        AudioHardwareServiceSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        if v > 0, isOutputMuted() { setOutputMuted(false) }
    }

    static func isOutputMuted() -> Bool {
        let id = defaultDevice(input: false)
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(id, &addr) else { return false }
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &muted)
        return muted != 0
    }

    static func setOutputMuted(_ on: Bool) {
        let id = defaultDevice(input: false)
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var value: UInt32 = on ? 1 : 0
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    // MARK: 마이크 음소거

    /// 음소거 속성이 없는 마이크는 입력 볼륨을 0으로 내렸다가 되돌린다.
    /// 앱이 꺼지거나 재부팅돼도 복구할 수 있게 저장한다. 마이크를 바꿔도 섞이지 않게 장치별로 기억한다.
    private static var mutedInputVolumes: [String: Float] {
        get { UserDefaults.standard.dictionary(forKey: "mutedInputVolumes") as? [String: Float] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "mutedInputVolumes") }
    }

    /// 다시 꽂거나 재부팅해도 같은 장치 고유 이름.
    private static func uid(_ id: AudioDeviceID) -> String {
        var addr = address(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return "" }
        return value?.takeRetainedValue() as String? ?? ""
    }

    /// 크기를 읽을 수 없는 마이크는 nil.
    private static func inputVolume(of id: AudioDeviceID) -> Float32? {
        var addr = address(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeInput)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(id, &addr),
              AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func isSilent(_ id: AudioDeviceID) -> Bool { inputVolume(of: id).map { $0 < 0.001 } ?? false }

    private static func canSet(_ selector: AudioObjectPropertySelector, of id: AudioDeviceID) -> Bool {
        var addr = address(selector, kAudioDevicePropertyScopeInput)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(id, &addr)
            && AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    private static func setInputVolume(_ value: Float32, of id: AudioDeviceID) {
        var addr = address(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeInput)
        var value = value
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    /// 장치를 구분하지 않던 0.2.3 이하 버전의 기록을 장치별 기록으로 옮긴다. 켤 때 한 번 부른다.
    static func migrateMutedVolume() {
        guard let old = (UserDefaults.standard.object(forKey: "savedInputVolume") as? NSNumber)?.floatValue else { return }
        UserDefaults.standard.removeObject(forKey: "savedInputVolume")
        let inputs = [defaultDevice(input: true)] + all().filter(\.hasInput).map(\.id)
        guard old > 0.001, let id = inputs.first(where: { !canSet(kAudioDevicePropertyMute, of: $0) && isSilent($0) }) else { return }
        mutedInputVolumes[uid(id)] = old
    }

    /// 볼륨 0 방식으로 음소거해 둔 마이크를 원래 볼륨으로 돌린다.
    static func restoreMicIfMutedByVolume() {
        var saved = mutedInputVolumes
        guard !saved.isEmpty else { return }
        // 지금 빠져 있는 마이크는 기록을 남겨 두었다가 다음에 되돌린다.
        for device in all() where device.hasInput {
            // 그사이 다른 곳에서 크기를 올렸으면 그 값을 그대로 둔다.
            if let volume = saved.removeValue(forKey: uid(device.id)), isSilent(device.id) { setInputVolume(volume, of: device.id) }
        }
        mutedInputVolumes = saved
    }

    static func isMicMuted() -> Bool {
        let id = defaultDevice(input: true)
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeInput)
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(id, &addr) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &muted) }
        // 음소거 속성을 바꿀 수 없는 마이크는 크기가 0이면 꺼진 것이다.
        return muted != 0 || (!canSet(kAudioDevicePropertyMute, of: id) && isSilent(id))
    }

    /// 음소거 상태를 바꾸고 바뀐 뒤 상태(true = 음소거)를 돌려준다.
    @discardableResult
    static func toggleMicMute() -> Bool {
        let id = defaultDevice(input: true)
        if canSet(kAudioDevicePropertyMute, of: id) {
            var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeInput)
            var value: UInt32 = isMicMuted() ? 0 : 1
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            return value != 0
        }
        // 크기도 바꿀 수 없는 마이크는 끌 방법이 없다. 꺼졌다고 잘못 알리지 않는다.
        guard canSet(kAudioDevicePropertyVolumeScalar, of: id), let current = inputVolume(of: id) else { return isMicMuted() }
        let uid = uid(id)
        if isSilent(id) {
            // 원래 크기를 모르면(다른 곳에서 0으로 내림) 절반으로 켠다.
            setInputVolume(mutedInputVolumes[uid] ?? 0.5, of: id)
            mutedInputVolumes[uid] = nil
            return false
        }
        mutedInputVolumes[uid] = current
        setInputVolume(0, of: id)
        return true
    }
}
