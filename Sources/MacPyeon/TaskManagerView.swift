import AppKit
import MacPyeonCore
import SwiftUI

/// 윈도우 작업 관리자처럼 프로그램별 CPU·메모리·GPU 사용량을 보고 종료한다.
struct TaskManagerView: View {
    @ObservedObject private var monitor = ProcessMonitor.shared
    @ObservedObject private var system = SystemMonitor.shared
    /// 검색어·범위·정렬·펼침은 창을 닫았다 열어도 남게 화면 밖에 둔다(닫으면 화면은 버린다).
    @ObservedObject private var ui = TaskManagerState.shared
    @State private var selection: ProcessRow.ID?
    @State private var confirmForce: ProcessRow?
    @State private var adminTarget: ProcessRow?
    /// `--demo-taskmanager`(화면 확인용): 묶음을 모두 펼쳐 둔다.
    static var demoExpandAll = false
    private func isExpanded(_ row: ProcessRow) -> Bool { Self.demoExpandAll || ui.expanded.contains(row.id) }

    enum Scope: String, CaseIterable {
        case apps = "앱"
        case mine = "내 프로세스"
        case all = "모든 프로세스"
    }

    private var visibleRows: [ProcessRow] {
        monitor.rows
            .filter { row in
                switch ui.scope {
                case .apps: return row.isApp && row.app?.activationPolicy == .regular
                case .mine: return row.isMine
                case .all: return true
                }
            }
            .filter { ui.query.isEmpty || matches($0) || ($0.children ?? []).contains(where: matches) }
            .sorted(using: ui.sortOrder)
            .flatMap { row -> [ProcessRow] in
                // 펼친 묶음은 바로 아래에 안의 프로세스를 같은 기준으로 정렬해 끼운다.
                guard let children = row.children, isExpanded(row) else { return [row] }
                return [row] + children.sorted(using: ui.sortOrder)
            }
    }

    private func toggle(_ row: ProcessRow) {
        if ui.expanded.contains(row.id) { ui.expanded.remove(row.id) } else { ui.expanded.insert(row.id) }
    }

    private func matches(_ row: ProcessRow) -> Bool {
        row.name.localizedCaseInsensitiveContains(ui.query) || "\(row.pid)" == ui.query
    }

    private func findRow(_ id: ProcessRow.ID?) -> ProcessRow? {
        guard let id else { return nil }
        return monitor.rows.lazy.compactMap { $0.find(id) }.first
    }

    private var selectedRow: ProcessRow? { findRow(selection) }

    var body: some View {
        VStack(spacing: 0) {
            summary
            Divider()
            HStack {
                Picker("", selection: $ui.scope) {
                    ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
                Toggle("도우미 프로세스를 앱으로 묶기", isOn: $monitor.groupByApp)
                    .toggleStyle(.checkbox)
                Spacer()
                TextField("이름 또는 PID 검색", text: $ui.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
            .padding(10)

            // 묶은 줄은 ▸를 눌러 펼치면 안의 프로세스를 하나씩 보고 따로 끝낼 수 있다(윈도우 작업 관리자처럼).
            Table(visibleRows, selection: $selection, sortOrder: $ui.sortOrder) {
                TableColumn("이름", value: \.name) { row in
                    HStack(spacing: 6) {
                        if row.depth > 0 {
                            Spacer().frame(width: 26)
                        } else if row.children != nil {
                            Button { toggle(row) } label: {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .rotationEffect(.degrees(isExpanded(row) ? 90 : 0))
                                    .frame(width: 14, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(ui.expanded.contains(row.id) ? "접기" : "펼쳐서 프로세스 하나씩 보기")
                        } else {
                            Spacer().frame(width: 14)
                        }
                        if let icon = row.app?.icon {
                            Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "gearshape").foregroundStyle(.secondary).frame(width: 16)
                        }
                        Text(row.name).lineLimit(1)
                        if row.children != nil {
                            Text("(\(row.pids.count))").font(.caption).foregroundStyle(.secondary)
                                .help("프로세스 \(row.pids.count)개. 펼치면 하나씩 보고 따로 끝낼 수 있어요")
                        }
                    }
                }
                .width(min: 180, ideal: 260)
                TableColumn("CPU", value: \.cpu) { row in
                    Text(String(format: "%.1f%%", row.cpu * 100)).monospacedDigit()
                        .foregroundStyle(heat(row.cpu / 1.0))
                }
                .width(70)
                TableColumn("메모리", value: \.memory) { row in
                    Text(Format.memory(row.memory)).monospacedDigit()
                        .foregroundStyle(heat(Double(row.memory) / Double(max(system.memoryTotal, 1)) * 8))
                }
                .width(80)
                TableColumn("GPU", value: \.gpu) { row in
                    Text(row.gpu > 0.0005 ? String(format: "%.1f%%", row.gpu * 100) : "–").monospacedDigit()
                        .foregroundStyle(heat(row.gpu * 2))
                }
                .width(60)
                TableColumn("PID", value: \.pid) { row in
                    Text(verbatim: String(row.pid)).monospacedDigit().foregroundStyle(.secondary)
                }
                .width(60)
                TableColumn("사용자", value: \.user) { row in
                    Text(row.user).foregroundStyle(.secondary)
                }
                .width(70)
            }
            .contextMenu(forSelectionType: ProcessRow.ID.self) { ids in
                if let row = findRow(ids.first) {
                    Button("종료") { end(row, force: false) }.disabled(row.isProtected)
                    Button("강제 종료") { confirmForce = row }.disabled(row.isProtected)
                    if row.children != nil {
                        Button(ui.expanded.contains(row.id) ? "접기" : "펼쳐서 프로세스 보기") { toggle(row) }
                    }
                    if let url = row.app?.bundleURL {
                        Divider()
                        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
            } primaryAction: { ids in
                // 묶은 줄을 두 번 누르면 펼치거나 접는다.
                if let row = findRow(ids.first), row.children != nil { toggle(row) }
            }

            Divider()
            HStack {
                if let row = selectedRow {
                    Text(row.isProtected ? "\(row.name) — 시스템이 멈출 수 있어 종료를 막아 두었어요"
                         : row.children != nil ? "\(row.name) — 종료하면 안의 프로세스 \(row.pids.count)개가 함께 끝나요"
                         : row.depth > 0 ? "\(row.name) (PID \(row.pid)) — 이 프로세스만 끝내요" : row.name)
                        .foregroundStyle(row.isProtected ? .orange : .primary)
                        .lineLimit(1)
                } else {
                    Text("프로그램을 선택하세요").foregroundStyle(.secondary)
                }
                Spacer()
                Button("종료") { if let row = selectedRow { end(row, force: false) } }
                    .disabled(selectedRow?.isProtected ?? true)
                Button("강제 종료") { confirmForce = selectedRow }
                    .disabled(selectedRow?.isProtected ?? true)
                    .keyboardShortcut(.delete, modifiers: [.command])
            }
            .padding(10)
        }
        .frame(minWidth: 720, minHeight: 460)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirmForce != nil }, set: { if !$0 { confirmForce = nil } })) {
            Button("강제 종료", role: .destructive) {
                if let row = confirmForce { end(row, force: true) }
                confirmForce = nil
            }
        } message: {
            Text("저장하지 않은 작업은 사라집니다.")
        }
        .confirmationDialog("관리자 권한이 필요해요", isPresented: Binding(get: { adminTarget != nil }, set: { if !$0 { adminTarget = nil } })) {
            Button("관리자 암호로 강제 종료", role: .destructive) {
                if let row = adminTarget { monitor.terminateAsAdmin(row) }
                adminTarget = nil
            }
        } message: {
            Text("\(adminTarget?.name ?? "") 은(는) 시스템 계정으로 실행 중이에요. 관리자 암호를 입력하면 종료할 수 있어요.")
        }
    }

    private var confirmTitle: String { "\(confirmForce?.name ?? "")을(를) 강제 종료할까요?" }

    private var summary: some View {
        HStack(spacing: 24) {
            stat("CPU", Format.percent(system.cpu), system.cpuHistory, .blue)
            stat("메모리", "\(Format.memory(system.memoryUsed)) / \(Format.memory(system.memoryTotal))", system.memoryHistory, .purple)
            if let gpu = system.gpu { stat("GPU", Format.percent(gpu), nil, .pink) }
            VStack(alignment: .leading, spacing: 2) {
                Text("부하 (1·5·15분)").font(.caption).foregroundStyle(.secondary)
                Text(system.loadAverage.map { String(format: "%.2f", $0) }.joined(separator: " · ")).monospacedDigit()
            }
            Spacer()
        }
        .padding(12)
    }

    private func stat(_ title: String, _ value: String, _ history: [Double]?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(value).monospacedDigit().font(.headline)
                if let history { Sparkline(values: history, color: color).frame(width: 80, height: 20) }
            }
        }
    }

    private func heat(_ level: Double) -> Color {
        level > 0.8 ? .red : level > 0.4 ? .orange : .primary
    }

    private func end(_ row: ProcessRow, force: Bool) {
        if monitor.terminate(row, force: force) == .needsAdmin { adminTarget = row }
    }
}

final class TaskManagerState: ObservableObject {
    static let shared = TaskManagerState()
    @Published var query = ""
    @Published var scope: TaskManagerView.Scope = .apps
    @Published var sortOrder = [KeyPathComparator(\ProcessRow.cpu, order: .reverse)]
    /// 펼친 묶음 줄 id
    @Published var expanded = Set<String>()
}

/// 작업 관리자 창.
enum TaskManagerWindow {
    private static var window: NSWindow?
    private static var measuring = false

    /// 창이 보일 때만 프로세스를 잰다.
    private static func setMeasuring(_ on: Bool) {
        guard on != measuring else { return }
        measuring = on
        ProcessMonitor.shared.use(on)
        SystemMonitor.shared.use("taskManager", on, needs: [.cpu, .gpu, .memory])   // 위쪽 요약에 보이는 것만
    }

    static func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "작업 관리자"
            w.isReleasedWhenClosed = false
            w.center()
            w.contentMinSize = NSSize(width: 720, height: 460)
            w.setFrameAutosaveName("MacPyeonTaskManager2")
            if w.frame.width < 720 || w.frame.height < 460 {
                w.setContentSize(NSSize(width: 860, height: 600))
                w.center()
            }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
                setMeasuring(false)
                // 닫힌 창의 화면을 남겨 두면 수치가 바뀔 때마다 안 보이는 표를 계속 다시 그리고 메모리도 붙잡는다.
                DispatchQueue.main.async {
                    guard window?.isVisible == false else { return }
                    window?.contentView = nil
                    ProcessMonitor.shared.clear()
                    MemoryRelief.soon()
                }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: w, queue: .main) { _ in
                setMeasuring(false)
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: w, queue: .main) { _ in
                setMeasuring(true)
            }
            window = w
        }
        if window?.contentView == nil || !(window?.contentView is NSHostingView<TaskManagerView>) {
            window?.contentView = NSHostingView(rootView: TaskManagerView())
        }
        setMeasuring(true)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// 큰 화면을 닫은 뒤 풀린 메모리를 시스템에 바로 돌려준다(그냥 두면 앱이 계속 붙잡고 있는 것처럼 보인다).
enum MemoryRelief {
    private static var pending = false

    static func soon() {
        guard !pending else { return }
        pending = true
        // 화면이 완전히 정리된 뒤에 한다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            pending = false
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}
