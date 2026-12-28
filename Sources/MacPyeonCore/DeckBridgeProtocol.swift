import Foundation

/// 맥편해덱이 부를 수 있는 동작. 여기 있는 것만 받는다. 이름은 두 앱 사이의 약속이라 바꾸지 않는다.
public enum DeckCommand: String, CaseIterable, Sendable {
    case windowLeft = "window.left"
    case windowRight = "window.right"
    case windowTop = "window.top"
    case windowBottom = "window.bottom"
    case windowMaximize = "window.maximize"
    case windowCenter = "window.center"
    case windowRestore = "window.restore"
    case windowNextDisplay = "window.nextDisplay"
    case windowPreviousDisplay = "window.previousDisplay"
    case micMute = "mic.mute"
    case inputToggle = "input.toggle"
    case clipboardHistory = "clipboard.history"
    case pastePlain = "clipboard.pastePlain"
    case copyScreenText = "screen.copyText"
    case pickColor = "screen.pickColor"
    /// 막대로 정한 값(DeckRequest.value)으로.
    case brightness = "display.brightness"
    case brightnessUp = "display.brightnessUp"
    case brightnessDown = "display.brightnessDown"
    case displaySleep = "display.sleep"
    case darkMode = "display.darkMode"
    case desktopIcons = "desktop.hideIcons"
    case nextOutput = "sound.nextOutput"
    case nextInput = "sound.nextInput"
    case taskManager = "task.manager"
    case activityMonitor = "task.activityMonitor"
    case ports = "task.ports"
    case dashboard = "app.dashboard"
    case keepAwake = "power.keepAwake"
    case cleaning = "system.cleaning"
    case quitOthers = "apps.quitOthers"
    case quitAll = "apps.quitAll"
    case newTextFile = "file.newText"
    case terminalHere = "file.terminalHere"
    case normalizeNames = "file.normalizeNames"
    case zipForWindows = "file.zipForWindows"
    case unzip = "file.unzip"
    case ejectAll = "disk.ejectAll"
    case emptyTrash = "trash.empty"

    public var layout: WindowLayout? {
        switch self {
        case .windowLeft: return .leftHalf
        case .windowRight: return .rightHalf
        case .windowTop: return .topHalf
        case .windowBottom: return .bottomHalf
        case .windowMaximize: return .maximize
        case .windowCenter: return .center
        case .windowRestore: return .restore
        case .windowNextDisplay: return .nextDisplay
        case .windowPreviousDisplay: return .previousDisplay
        default: return nil
        }
    }

    /// 확인 창이나 파일 고르기 창을 띄우는 동작. 이미 창이 떠 있으면 겹쳐 띄우지 않는다.
    public var showsDialog: Bool {
        [.normalizeNames, .zipForWindows, .unzip, .emptyTrash].contains(self)
    }

    public var needsAccessibility: Bool { layout != nil || [.inputToggle, .pastePlain, .cleaning].contains(self) }
}

/// 버튼으로 밝기를 바꿀 때의 단계. 10% 눈금에 맞춰 움직인다.
public enum BrightnessStep {
    public static let minimum = 0.05

    public static func next(from value: Double, up: Bool) -> Double {
        let step = value * 10
        if up { return min(1, (step + 0.01).rounded(.up) / 10) }
        return min(value, max(minimum, (step - 0.01).rounded(.down) / 10))
    }
}

/// 맥편해덱 → 맥편해. 한 줄에 JSON 하나.
public struct DeckRequest: Codable, Equatable, Sendable {
    public var id: Int
    public var run: String
    /// 막대로 정하는 동작의 값(0...1).
    public var value: Double?
}

/// 맥편해 → 맥편해덱. 한 줄에 JSON 하나.
public struct DeckReply: Codable, Equatable, Sendable {
    public enum Failure: String, Codable, Sendable { case unknown, permission, disabled }
    public var version: Int?
    /// 이 버전이 지원하는 동작(연결 직후 한 번).
    public var actions: [String]?
    /// 켜져 있는 상태(마이크 음소거, 한글 입력, 다크 모드, 잠자기 방지 등). 바뀔 때마다.
    public var on: [String]?
    /// 막대로 정하는 동작의 지금 값(0...1). 바뀔 때마다.
    public var levels: [String: Double]?
    public var id: Int?
    public var error: Failure?

    public init(version: Int? = nil, actions: [String]? = nil, on: [String]? = nil, levels: [String: Double]? = nil, id: Int? = nil, error: Failure? = nil) {
        self.version = version
        self.actions = actions
        self.on = on
        self.levels = levels
        self.id = id
        self.error = error
    }
}

/// 들어온 바이트를 줄 단위로 나눈다. 한 줄이 너무 길면 nil(연결을 끊어야 함).
public struct LineBuffer: Sendable {
    private var data = Data()
    private let limit: Int
    public init(limit: Int = 4096) { self.limit = limit }

    public mutating func append(_ chunk: Data) -> [Data]? {
        data.append(chunk)
        var lines: [Data] = []
        while let end = data.firstIndex(of: 10) {
            lines.append(Data(data[data.startIndex..<end]))
            data = Data(data[data.index(after: end)...])
        }
        return data.count > limit || lines.contains { $0.count > limit } ? nil : lines
    }
}
