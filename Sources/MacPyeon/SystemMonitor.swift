import Combine
import Darwin
import Foundation
import IOKit
import IOKit.ps
import MacPyeonCore

struct BatteryInfo: Equatable {
    var percent: Double            // 0...1
    var isCharging: Bool
    var onAC: Bool
    var minutesRemaining: Int?     // 방전/충전까지 남은 시간
    var cycleCount: Int?
    var health: Double?            // 최대 용량 / 설계 용량
    var temperature: Double?       // °C
    var watts: Double?             // + 충전, - 방전
    var adapterWatts: Int?
}

struct ProcessUsage: Identifiable, Equatable {
    let id: Int32
    let name: String
    let cpu: Double
}

/// CPU·GPU·메모리·배터리·디스크·네트워크 상태를 주기적으로 읽는다.
/// 필요한 곳(메뉴 막대 표시, 경고, 설정 화면)이 있을 때만 돈다.
final class SystemMonitor: ObservableObject {
    static let shared = SystemMonitor()
    static let historyLength = 60

    @Published private(set) var cpu: Double = 0
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var gpu: Double?
    @Published private(set) var memoryUsed: UInt64 = 0
    @Published private(set) var memoryHistory: [Double] = []
    @Published private(set) var memoryPressure: Int = 1          // 1 정상, 2 주의, 4 위험
    @Published private(set) var battery: BatteryInfo?
    @Published private(set) var diskFree: UInt64 = 0
    @Published private(set) var diskTotal: UInt64 = 0
    @Published private(set) var netIn: Double = 0
    @Published private(set) var netOut: Double = 0
    @Published private(set) var netInHistory: [Double] = []
    @Published private(set) var netOutHistory: [Double] = []
    @Published private(set) var netSessionIn: UInt64 = 0
    @Published private(set) var netSessionOut: UInt64 = 0
    @Published private(set) var localIP: String?
    @Published private(set) var thermal: ProcessInfo.ThermalState = .nominal
    /// 1분·5분·15분 평균 부하(실행을 기다리는 작업 수). 코어 수보다 크면 밀려 있다는 뜻.
    @Published private(set) var loadAverage: [Double] = [0, 0, 0]
    @Published private(set) var topProcesses: [ProcessUsage] = []
    @Published private(set) var temperatures = Temperatures()
    @Published private(set) var temperatureHistory: [Double] = []

    let memoryTotal = ProcessInfo.processInfo.physicalMemory

    /// 매 측정 뒤에 불린다(메뉴 막대 표시, 경고 검사용).
    let sampled = PassthroughSubject<Void, Never>()

    /// 무엇을 잴지. 보는 곳이 필요한 것만 잰다(온도·GPU·디스크 여유 공간은 읽는 비용이 크다).
    struct Needs: OptionSet {
        let rawValue: Int
        static let cpu = Needs(rawValue: 1 << 0)
        static let memory = Needs(rawValue: 1 << 1)
        static let gpu = Needs(rawValue: 1 << 2)
        static let network = Needs(rawValue: 1 << 3)
        static let battery = Needs(rawValue: 1 << 4)
        static let disk = Needs(rawValue: 1 << 5)
        static let temperature = Needs(rawValue: 1 << 6)
        static let processes = Needs(rawValue: 1 << 7)
        static let details = Needs(rawValue: 1 << 8)   // 내부 IP
        static let all: Needs = [.cpu, .memory, .gpu, .network, .battery, .disk, .temperature, .details]
    }

    /// 지금 한 번만 잰다(메뉴처럼 그리기 직전에 값이 필요할 때).
    func sampleOnce(_ wanted: Needs = .all) {
        use("once", true, needs: wanted)
        use("once", false)
    }

    private var users: [String: (needs: Needs, interval: TimeInterval)] = [:]
    private var needs: Needs = []
    private var interval: TimeInterval = 0
    /// 새로 필요해진 항목. 다음 측정에서 주기와 상관없이 바로 읽는다.
    private var fresh: Needs = []
    private var timer: Timer?
    /// GPU 사용률은 순간값이라 많이 튄다. GPU를 보여 줄 때만 0.5초마다 재서 측정 주기 평균을 쓴다.
    private var gpuTimer: Timer?
    private var gpuSum = 0.0
    private var gpuCount = 0
    private var lastCPUTicks: (busy: UInt64, total: UInt64)?
    private var lastNet: (inBytes: UInt64, outBytes: UInt64, time: TimeInterval)?
    private var tick = 0
    private var lastSampleTime: TimeInterval = -.infinity
    private var temperatureReading = false
    /// 온도 센서는 센서마다 시스템에 물어봐서 느리다. 메인 스레드(키 입력 처리)를 막지 않게 한 줄로 따로 읽는다.
    private let sensorQueue = DispatchQueue(label: "macpyeon.sensors", qos: .utility)
    private var lastDiskRead: TimeInterval = -.infinity
    private var diskReading = false

    // MARK: 켜고 끄기

    /// 이름을 붙여 사용 등록한다. 필요한 항목과 주기를 함께 알린다. 아무도 안 쓰면 측정을 멈춘다.
    func use(_ name: String, _ on: Bool, needs wanted: Needs = .all, every seconds: TimeInterval = 2) {
        if on { users[name] = (wanted, seconds) } else { users[name] = nil }
        let newNeeds = users.values.reduce(Needs()) { $0.union($1.needs) }
        let newInterval = users.values.map(\.interval).min() ?? 0
        fresh.formUnion(newNeeds.subtracting(needs))
        needs = newNeeds

        if users.isEmpty {
            timer?.invalidate()
            timer = nil
            interval = 0
        } else if timer == nil || newInterval != interval {
            let startingFromIdle = timer == nil
            timer?.invalidate()
            interval = newInterval
            let t = Timer(timeInterval: newInterval, repeats: true) { [weak self] _ in self?.sample() }
            t.tolerance = newInterval * 0.1
            RunLoop.main.add(t, forMode: .common)
            timer = t
            if startingFromIdle || !fresh.isEmpty { sample() }
        } else if !fresh.isEmpty {
            sample()
        }

        let gpuLive = needs.contains(.gpu)
        if gpuLive && gpuTimer == nil {
            let g = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.sampleGPU() }
            g.tolerance = 0.1
            RunLoop.main.add(g, forMode: .common)
            gpuTimer = g
        } else if !gpuLive, let g = gpuTimer {
            g.invalidate()
            gpuTimer = nil
            gpuSum = 0
            gpuCount = 0
        }
    }

    // MARK: 측정

    /// 값이 바뀔 때만 넣는다(그대로인데 넣으면 보고 있는 화면이 쓸데없이 다시 그려진다).
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<SystemMonitor, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    private func sample() {
        tick += 1
        let due = { (need: Needs, every: Int) -> Bool in
            self.needs.contains(need) && (self.fresh.contains(need) || self.tick % every == 0)
        }
        // 주기 사이에 끼어든 측정(새 항목이 생겨 바로 잼)이 직전 측정과 너무 가까우면,
        // 아주 짧은 구간으로 계산한 CPU·네트워크 값은 크게 튀므로 건너뛴다.
        let now = ProcessInfo.processInfo.systemUptime
        let longEnough = now - lastSampleTime >= 1
        if longEnough { lastSampleTime = now }
        if needs.contains(.cpu), longEnough || fresh.contains(.cpu), let c = readCPU() { set(\.cpu, c); push(&cpuHistory, c) }
        if needs.contains(.gpu) {
            // 지난 측정 이후 0.5초마다 모은 GPU 값의 평균
            if gpuCount > 0 { set(\.gpu, gpuSum / Double(gpuCount)) } else { set(\.gpu, readGPU()) }
            gpuSum = 0
            gpuCount = 0
        }
        if needs.contains(.memory) {
            let used = readMemoryUsed()
            set(\.memoryUsed, used)
            push(&memoryHistory, Double(used) / Double(max(memoryTotal, 1)))
            set(\.memoryPressure, readMemoryPressure())
        }
        if needs.contains(.network), longEnough || fresh.contains(.network) { readNetwork() }
        set(\.thermal, ProcessInfo.processInfo.thermalState)
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 { set(\.loadAverage, loads) }
        if due(.battery, 5) { set(\.battery, readBattery()) }
        if needs.contains(.disk) { readDiskIfDue() }
        if due(.details, 5) { set(\.localIP, readLocalIP()) }
        if due(.processes, 3) { readTopProcesses() }
        // 한동안 안 쟀던 온도 기록은 지금 값과 이어지지 않으니 새로 쌓는다.
        if fresh.contains(.temperature) { temperatureHistory = [] }
        if due(.temperature, 2) || (needs.contains(.temperature) && temperatures.chipAverage == nil) { readTemperatures() }
        fresh = []
        sampled.send()
    }

    private func push(_ history: inout [Double], _ value: Double) {
        history.append(value)
        if history.count > Self.historyLength { history.removeFirst(history.count - Self.historyLength) }
    }

    private func readCPU() -> Double? {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let user = UInt64(load.cpu_ticks.0), system = UInt64(load.cpu_ticks.1)
        let idle = UInt64(load.cpu_ticks.2), nice = UInt64(load.cpu_ticks.3)
        let busy = user + system + nice, total = busy + idle
        defer { lastCPUTicks = (busy, total) }
        guard let last = lastCPUTicks, total > last.total else { return nil }
        return Double(busy - last.busy) / Double(total - last.total)
    }

    private func readMemoryUsed() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let page = UInt64(vm_kernel_page_size)
        // 활동 모니터의 '사용된 메모리' = 앱 메모리 + 와이어드 + 압축됨
        let app = UInt64(stats.internal_page_count) - UInt64(min(stats.purgeable_count, stats.internal_page_count))
        return (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
    }

    private func readMemoryPressure() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return Int(level)
    }

    private func sampleGPU() {
        guard let value = readGPU() else { return }
        gpuSum += value
        gpuCount += 1
    }

    private func readGPU() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                let util = stats["Device Utilization %"] as? NSNumber else { continue }
            best = max(best ?? 0, util.doubleValue / 100)
        }
        return best
    }

    private func readBattery() -> BatteryInfo? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            let current = (desc[kIOPSCurrentCapacityKey] as? Int) ?? 0
            let max = (desc[kIOPSMaxCapacityKey] as? Int) ?? 100
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let onAC = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let key = charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            let minutes = (desc[key] as? Int).flatMap { $0 > 0 ? $0 : nil }
            var info = BatteryInfo(percent: Double(current) / Double(Swift.max(max, 1)), isCharging: charging,
                                   onAC: onAC, minutesRemaining: minutes)
            readSmartBattery(into: &info)
            if onAC, let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
                info.adapterWatts = adapter[kIOPSPowerAdapterWattsKey] as? Int
            }
            return info
        }
        return nil
    }

    private func readSmartBattery(into info: inout BatteryInfo) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { return }
        info.cycleCount = dict["CycleCount"] as? Int
        let design = dict["DesignCapacity"] as? Int
        let maxCap = (dict["AppleRawMaxCapacity"] as? Int) ?? (dict["NominalChargeCapacity"] as? Int)
        if let design, let maxCap, design > 0 { info.health = min(Double(maxCap) / Double(design), 1.0) }
        if let t = dict["Temperature"] as? Int { info.temperature = Double(t) / 100 }
        if let mv = dict["Voltage"] as? Int, let ma = dict["Amperage"] as? Int {
            info.watts = Double(mv) * Double(ma) / 1_000_000
        }
    }

    private func readTemperatures() {
        guard !temperatureReading else { return }
        temperatureReading = true
        sensorQueue.async {
            let t = TemperatureSensors.read()
            DispatchQueue.main.async {
                self.temperatureReading = false
                guard self.needs.contains(.temperature) else { return }
                self.set(\.temperatures, t)
                if let c = t.chipAverage { self.push(&self.temperatureHistory, min(c / 110, 1)) }
            }
        }
    }

    /// 디스크 여유 공간('중요한 용도로 쓸 수 있는 공간')은 시스템이 지울 수 있는 캐시까지 계산해서 수십 ms 걸린다.
    /// 처음 한 번만 바로 읽고, 그다음은 30초마다 백그라운드에서 읽는다.
    private func readDiskIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !diskReading, fresh.contains(.disk) || now - lastDiskRead >= 30 else { return }
        lastDiskRead = now
        if diskTotal == 0 {
            let (total, free) = Self.readDisk()
            set(\.diskTotal, total)
            set(\.diskFree, free)
            return
        }
        diskReading = true
        DispatchQueue.global(qos: .utility).async {
            let (total, free) = Self.readDisk()
            DispatchQueue.main.async {
                self.diskReading = false
                self.set(\.diskTotal, total)
                self.set(\.diskFree, free)
            }
        }
    }

    private static func readDisk() -> (total: UInt64, free: UInt64) {
        let url = URL(fileURLWithPath: "/")
        let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return (UInt64(values?.volumeTotalCapacity ?? 0), UInt64(values?.volumeAvailableCapacityForImportantUsage ?? 0))
    }

    private func readNetwork() {
        var inBytes: UInt64 = 0, outBytes: UInt64 = 0
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return }
        defer { freeifaddrs(addrs) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = ifa.pointee.ifa_data else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            // 실제 네트워크 장치만(Wi-Fi·이더넷·셀룰러). VPN(utun)은 중복 집계라 뺀다.
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            inBytes += UInt64(d.ifi_ibytes)
            outBytes += UInt64(d.ifi_obytes)
        }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastNet = (inBytes, outBytes, now) }
        guard let last = lastNet, now > last.time else { return }
        // if_data 카운터는 32비트라 4GB마다 0으로 돌아간다.
        // 인터페이스가 사라지면 합계가 줄 수 있다. 32비트 한 바퀴 넘김으로 보이는 경우만 보정하고 나머지는 0.
        func delta(_ new: UInt64, _ old: UInt64) -> UInt64 {
            if new >= old { return new - old }
            let wrapped = new &+ (1 << 32) &- old
            return wrapped < (1 << 31) ? wrapped : 0
        }
        let di = delta(inBytes, last.inBytes), dout = delta(outBytes, last.outBytes)
        if di > 0 { netSessionIn += di }
        if dout > 0 { netSessionOut += dout }
        // 한참 안 쟀으면(측정이 멈췄다 다시 시작) 그 사이 평균은 지금 속도가 아니라서 0으로 두고 다음 측정을 기다린다.
        guard now - last.time <= 60 else {
            set(\.netIn, 0)
            set(\.netOut, 0)
            return
        }
        set(\.netIn, Double(di) / (now - last.time))
        set(\.netOut, Double(dout) / (now - last.time))
        push(&netInHistory, netIn)
        push(&netOutHistory, netOut)
    }

    private func readLocalIP() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        var found: String?
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if name == "en0" { return ip }
                found = found ?? ip
            }
        }
        return found
    }

    private func readTopProcesses() {
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-Aceo", "pid=,pcpu=,comm=", "-r"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(8)
            let result: [ProcessUsage] = lines.compactMap { line in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3, let pid = Int32(parts[0]), let cpu = Double(parts[1]) else { return nil }
                return ProcessUsage(id: pid, name: String(parts[2]), cpu: cpu)
            }
            DispatchQueue.main.async { if self.topProcesses != result { self.topProcesses = result } }
        }
    }
}

extension ProcessInfo.ThermalState {
    var title: String {
        switch self {
        case .nominal: return "정상"
        case .fair: return "약간 따뜻함"
        case .serious: return "뜨거움"
        case .critical: return "매우 뜨거움"
        @unknown default: return "알 수 없음"
        }
    }
}

// MARK: - 온도

struct Temperatures: Equatable {
    /// 칩(SoC) 다이 센서 평균·최고 (°C). Apple Silicon은 CPU·GPU가 한 칩이다.
    var chipAverage: Double?
    var chipMax: Double?
    var ssd: Double?
    var battery: Double?
}

/// HID 온도 센서(관리자 권한 필요 없음). 센서 이름은 Apple Silicon 기준.
enum TemperatureSensors {
    private typealias CreateClient = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Int32
    private typealias CopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloat = @convention(c) (CFTypeRef, Int32) -> Double

    private static let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static func sym<T>(_ name: String, _ type: T.Type) -> T? {
        dlsym(handle, name).map { unsafeBitCast($0, to: type) }
    }
    private static let createClient = sym("IOHIDEventSystemClientCreate", CreateClient.self)
    private static let setMatching = sym("IOHIDEventSystemClientSetMatching", SetMatching.self)
    private static let copyServices = sym("IOHIDEventSystemClientCopyServices", CopyServices.self)
    private static let copyProperty = sym("IOHIDServiceClientCopyProperty", CopyProperty.self)
    private static let copyEvent = sym("IOHIDServiceClientCopyEvent", CopyEvent.self)
    private static let getFloat = sym("IOHIDEventGetFloatValue", GetFloat.self)

    private static let temperatureEvent: Int64 = 15

    /// 센서 연결. 센서 목록이 이 연결에 매여 있어서, 연결이 해제되면 센서를 읽는 순간 앱이 죽는다. 앱이 끝날 때까지 붙잡아 둔다.
    private static let client: CFTypeRef? = createClient?(kCFAllocatorDefault)?.takeRetainedValue()

    /// 센서 목록은 한 번만 만든다.
    private static let services: [(name: String, service: CFTypeRef)] = {
        guard let client, let setMatching, let copyServices, let copyProperty else { return [] }
        _ = setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let list = (copyServices(client)?.takeRetainedValue() as? [CFTypeRef]) ?? []
        return list.map { s in
            ((copyProperty(s, "Product" as CFString)?.takeRetainedValue() as? String) ?? "", s)
        }
    }()

    static func read() -> Temperatures {
        guard client != nil, let copyEvent, let getFloat else { return Temperatures() }
        var chip: [Double] = [], ssd: [Double] = [], battery: [Double] = []
        for (name, service) in services {
            guard let event = copyEvent(service, temperatureEvent, 0, 0)?.takeRetainedValue() else { continue }
            let t = getFloat(event, Int32(temperatureEvent << 16))
            guard t > 0, t < 130 else { continue }   // 고장·미사용 센서는 엉터리 값을 낸다
            if name.contains("tdie") { chip.append(t) }
            else if name.hasPrefix("NAND") { ssd.append(t) }
            else if name.lowercased().contains("battery") { battery.append(t) }
        }
        func avg(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
        return Temperatures(chipAverage: avg(chip), chipMax: chip.max(), ssd: avg(ssd), battery: avg(battery))
    }
}
