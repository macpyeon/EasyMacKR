import AppKit
import MacPyeonCore
import SwiftUI

/// `MacPyeon --docs-shots <폴더>` : README용 기능별 화면을 만든다.
/// 맥편해 창을 하나씩 띄워 그 창만 찍고(화면 전체는 찍지 않음), 따로 찍은 바탕화면 그림 위 같은 자리에 얹는다.
/// 클립보드는 예시 기록만, 창 전환은 MACPYEON_DOCS_WINDOWS에 적은 제목의 창만 보여 준다.
enum DocsShots {
    private struct Shot {
        let name: String
        /// 창을 띄우고 찍을 창 번호를 돌려준다.
        let show: () -> Int?
        var wait: TimeInterval = 1.5
        var hide: () -> Void = {}
    }

    private static var outDir = ""
    private static var wallpaper: NSImage?
    private static let pad: CGFloat = 44
    /// 시작할 때 정한 화면(주 모니터). 배치·바탕화면·합성 모두 이 화면 기준.
    private static var screen: NSScreen { NSScreen.screens[0] }
    /// 패널 탭은 디스크에 남지 않는 인자 영역에만 넣는다(중간에 끝나도 사용자 설정이 그대로).
    private static func setPanelTab(_ tab: String) {
        UserDefaults.standard.setVolatileDomain(["panelTab": tab], forName: UserDefaults.argumentDomain)
    }

    static func run(to dir: String) {
        outDir = dir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        ClipboardHistory.docsDemo = true
        wallpaper = captureWallpaper()
        guard wallpaper != nil else { print("✗ 바탕화면을 찍지 못했어요"); exit(1) }

        let store = FeatureStore()
        SystemMonitor.shared.use("docs", true, needs: SystemMonitor.Needs.all.union(.processes))
        Displays.shared.refresh()

        var shots: [Shot] = []
        let panel = QuickPanel(store: store)
        for tab in ["dashboard", "display", "sound", "battery", "calendar", "awake", "tools", "toggles"] {
            shots.append(Shot(name: "panel-\(tab)", show: {
                setPanelTab(tab)
                panel.show(anchor: NSPoint(x: screen.frame.maxX - 260, y: screen.visibleFrame.maxY))
                return panel.windowNumber
            }, wait: tab == "dashboard" ? 20 : 1.2, hide: { panel.close() }))
        }

        let navigation = SettingsNavigation()
        var settings: NSWindow?
        let pages: [(String, SettingsView.Page)] = [("general", .general), ("dashboard", .dashboard), ("displays", .displays)]
            + FeatureCategory.allCases.map { ($0.rawValue, .category($0)) }
        for (name, page) in pages {
            shots.append(Shot(name: "settings-\(name)", show: {
                navigation.page = page
                if settings == nil {
                    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                    w.title = "맥편해 설정"
                    w.isReleasedWhenClosed = false
                    w.contentView = NSHostingView(rootView: SettingsView(store: store, navigation: navigation))
                    w.center()
                    settings = w
                }
                NSApp.activate(ignoringOtherApps: true)
                settings?.makeKeyAndOrderFront(nil)
                return settings?.windowNumber
            }, wait: name == "dashboard" ? 3 : 1.2))
        }
        shots.append(Shot(name: "settings-cliphistory", show: {
            navigation.page = .clipboard
            return settings?.windowNumber
        }, hide: { settings?.orderOut(nil) }))

        shots.append(Shot(name: "taskmanager", show: {
            TaskManagerWindow.show()
            let w = NSApp.windows.first { $0.title == "작업 관리자" }
            w?.setFrameAutosaveName("")   // 사용자가 둔 작업 관리자 위치를 덮어쓰지 않게
            w?.center()
            return w?.windowNumber
        }, wait: 4, hide: { NSApp.windows.first { $0.title == "작업 관리자" }?.performClose(nil) }))

        shots.append(Shot(name: "clipboard", show: {
            ClipboardPanel.shared.show()
            let w = NSApp.windows.first { $0.windowNumber == ClipboardPanel.shared.windowNumber }
            if let w { let s = screen; w.setFrameOrigin(NSPoint(x: s.frame.midX - w.frame.width / 2, y: s.frame.midY - w.frame.height / 2)) }
            return ClipboardPanel.shared.windowNumber
        }, hide: { ClipboardPanel.shared.close() }))

        if let titles = ProcessInfo.processInfo.environment["MACPYEON_DOCS_WINDOWS"]?.split(separator: "|").map(String.init) {
            shots.append(Shot(name: "switcher", show: {
                WindowSwitcher.demo = true
                WindowSwitcher.docsFilter = { w in titles.contains(w.title) || titles.contains(w.appName) }
                WindowSwitcher.shared.open(forward: true)
                return nil  // 목록은 조금 뒤에 뜬다. 아래에서 다시 찾는다.
            }, wait: 3))
        }

        if let only = ProcessInfo.processInfo.environment["MACPYEON_DOCS_ONLY"] {
            shots = shots.filter { $0.name.hasPrefix(only) }
        }

        func step(_ i: Int) {
            guard i < shots.count else {
                exit(0)
            }
            let shot = shots[i]
            let number = shot.show()
            func attempt(_ n: Int) {
                let id = number ?? (shot.name == "switcher" ? WindowSwitcher.shared.panelWindowNumber : nil)
                guard let id else { print("✗ \(shot.name): 창을 못 찾음"); finish(); return }
                if capture(windowNumber: id, name: shot.name) { finish(); return }
                guard n < 5 else { print("✗ \(shot.name): 계속 비어 있음"); finish(); return }
                // 창을 살짝 다시 그리게 하고 잠깐 뒤 다시 찍는다.
                NSApp.windows.first { $0.windowNumber == id }?.display()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { attempt(n + 1) }
            }
            func finish() {
                shot.hide()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { step(i + 1) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + shot.wait) { attempt(1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { step(0) }
    }

    /// 바탕화면 그림만 담긴 창(WindowManager의 "Wallpaper")을 찍는다.
    private static func captureWallpaper() -> NSImage? {
        let main = screen
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let height = NSScreen.screens[0].frame.height
        let mainTopLeft = CGRect(x: main.frame.minX, y: height - main.frame.maxY, width: main.frame.width, height: main.frame.height)
        for info in list where (info[kCGWindowName as String] as? String) == "Wallpaper" {
            guard let number = info[kCGWindowNumber as String] as? Int,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0) == mainTopLeft else { continue }
            let path = NSTemporaryDirectory() + "macpyeon-wallpaper.png"
            guard screencapture(number, to: path), let image = NSImage(contentsOfFile: path) else { continue }
            image.size = main.frame.size
            return image
        }
        return nil
    }

    @discardableResult
    private static func screencapture(_ windowNumber: Int, to path: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(windowNumber)", path]
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
    }

    /// 창만 찍어(그림자 없이) 바탕화면 그림의 같은 자리에 그림자와 함께 얹고, 둘레 여백까지 잘라 저장한다.
    /// 창이 아직 그려지지 않아 비어 있으면 false(조금 뒤 다시 찍는다).
    @discardableResult
    private static func capture(windowNumber: Int, name: String) -> Bool {
        guard let wallpaper,
              let window = NSApp.windows.first(where: { $0.windowNumber == windowNumber }) else { print("✗ \(name)"); return true }
        let raw = NSTemporaryDirectory() + "macpyeon-\(name).png"
        guard screencapture(windowNumber, to: raw), let shot = NSImage(contentsOfFile: raw) else { print("✗ \(name): 찍기 실패"); return true }
        guard isDrawn(raw) else { return false }
        let frame = window.frame
        let crop = frame.insetBy(dx: -pad, dy: -pad).intersection(screen.frame)
        let scale = screen.backingScaleFactor
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(crop.width * scale), pixelsHigh: Int(crop.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            print("✗ \(name): 창이 주 모니터 밖에 있어요"); return true
        }
        rep.size = crop.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        wallpaper.draw(in: NSRect(x: screen.frame.minX - crop.minX, y: screen.frame.minY - crop.minY,
                                  width: screen.frame.width, height: screen.frame.height))
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.set()
        shot.draw(in: NSRect(x: frame.minX - crop.minX, y: frame.minY - crop.minY, width: frame.width, height: frame.height))
        NSGraphicsContext.restoreGraphicsState()
        let url = URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png")
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        if ProcessInfo.processInfo.environment["MACPYEON_DOCS_KEEP"] == nil { try? FileManager.default.removeItem(atPath: raw) }
        print("✓ \(url.path)")
        fflush(stdout)
        return true
    }

    /// 가운데 세로줄을 훑어 불투명한 점이 절반 넘게 있으면 그려진 것으로 본다.
    private static func isDrawn(_ path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path), let bitmap = NSBitmapImageRep(data: data) else { return false }
        let x = bitmap.pixelsWide / 2
        let ys = stride(from: bitmap.pixelsHigh / 10, to: bitmap.pixelsHigh * 9 / 10, by: max(1, bitmap.pixelsHigh / 40))
        let opaque = ys.filter { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.5 }.count
        return opaque * 2 > Array(ys).count
    }
}
