import AppKit
import EC2DockCore
import SwiftUI

@main
struct EC2DockApp: App {
    /// `--sample-data`로 실행하면 AWS를 호출하지 않고 샘플 데이터와 Mock을 사용한다.
    private static let usesSampleData = CommandLine.arguments.contains("--sample-data")

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ViewState private var state: AppState
    @ViewState private var terminals: TerminalSessionStore
    @ViewState private var connections: ConnectionCoordinator
    @ViewState private var updater = AppUpdater()

    init() {
        // `swift run`으로 실행할 때도 Dock 아이콘과 키보드 포커스를 갖도록 한다.
        NSApplication.shared.setActivationPolicy(.regular)
        // 창 탭(보기 > 탭 막대 보기의 +)으로 두 번째 창이 생기지 않게 한다.
        NSWindow.allowsAutomaticWindowTabbing = false
        let state = Self.usesSampleData ? AppState.sample() : AppState.live(store: JSONFileStore.applicationSupport)
        let terminals = TerminalSessionStore()
        _state = ViewState(initialValue: state)
        _terminals = ViewState(initialValue: terminals)
        _connections = ViewState(initialValue: ConnectionCoordinator(state: state, terminals: terminals))
    }

    var body: some Scene {
        WindowGroup(Self.usesSampleData ? "EC2Dock (샘플 데이터)" : "EC2Dock") {
            ContentView()
                .environment(state)
                .environment(terminals)
                .environment(connections)
                .frame(minWidth: 1000, minHeight: 600)
                .background(MainWindowAccessor { window in
                    terminals.mainWindow = window
                    if let window { appDelegate.adoptMainWindow(window) }
                })
                .modifier(TerminalAppearanceSync(state: state, terminals: terminals))
                .onAppear {
                    appDelegate.terminals = terminals
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .commands {
            // 창은 하나만 쓴다: 터미널 화면과 ⌘W 처리가 메인 창 하나를 기준으로 동작한다.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                if updater.isAvailable {
                    Button("업데이트 확인…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
            }
            TerminalCommands(state: state, terminals: terminals)
        }

        Settings {
            PreferencesView()
                .environment(state)
                .environment(terminals)
                .environment(updater)
                .frame(width: 560, height: 600)
        }
    }
}

/// 연결 중인 세션이 있으면 앱 종료(⌘Q) 전에 확인한다.
/// 메인 창은 닫으면 숨기고, Dock 아이콘을 누르면 다시 보여준다.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var terminals: TerminalSessionStore?
    private weak var mainWindow: NSWindow?
    private let closeInterceptor = MainWindowCloseInterceptor()

    /// 창은 하나만 쓰고 "새 창" 메뉴를 없앴기 때문에, 창을 실제로 닫으면 Dock 아이콘을 눌러도 다시 열 수 없다.
    /// 그래서 닫기(빨간 버튼·메뉴의 닫기)를 숨기기로 바꾼다. 열려 있던 터미널 세션과 화면도 그대로 남는다.
    func adoptMainWindow(_ window: NSWindow) {
        mainWindow = window
        closeInterceptor.install(on: window)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let window = mainWindow else { return true }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let count = terminals?.runningSessionCount, count > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "연결 중인 터미널·파일 전송 \(count)개가 있습니다"
        alert.informativeText = "EC2Dock을 종료하면 모든 ssh 연결과 파일 전송이 끊깁니다."
        alert.addButton(withTitle: "종료")
        alert.addButton(withTitle: "취소")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

/// 메인 창(NSWindow)을 알려준다. ⌘W 가로채기를 메인 창으로 한정하는 데 쓴다.
private struct MainWindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onWindow(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(nsView.window) }
    }
}

/// 설정의 글꼴 크기·테마와 시스템 다크 모드를 열린 터미널에 반영한다.
private struct TerminalAppearanceSync: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let state: AppState
    let terminals: TerminalSessionStore

    func body(content: Content) -> some View {
        let appearance = TerminalAppearance(fontSize: state.preferences.terminalFontSize,
                                            theme: state.preferences.terminalTheme,
                                            systemIsDark: colorScheme == .dark)
        content
            .onChange(of: appearance, initial: true) { _, newValue in
                terminals.appearance = newValue
            }
    }
}

/// 메뉴 막대 "터미널" 메뉴와 단축키 (iTerm2 관례를 따름)
private struct TerminalCommands: Commands {
    let state: AppState
    let terminals: TerminalSessionStore

    var body: some Commands {
        CommandMenu("터미널") {
            Button("좌우로 분할") { terminals.requestSplit(axis: .horizontal) }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(!terminals.canSplit)
            Button("위아래로 분할") { terminals.requestSplit(axis: .vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!terminals.canSplit)
            Button("이 칸 닫기") { terminals.requestCloseFocusedPane() }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(terminals.activeTab == nil)

            Divider()

            Button(terminals.isBroadcastActive ? "동시 입력 끄기" : "동시 입력 켜기") { terminals.toggleBroadcast() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!terminals.canBroadcast)

            Button(terminals.isFocusMode ? "목록 다시 보기" : "터미널 넓게 보기") { terminals.isFocusMode.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(terminals.activeTab == nil && !terminals.isFocusMode)
            Button("터미널에서 찾기…") { terminals.showFindBar() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(terminals.activeTerminalTab == nil)
            Button("다음 찾기") { terminals.find() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(terminals.activeTerminalTab == nil || terminals.findQuery.isEmpty)
            Button("이전 찾기") { terminals.find(backwards: true) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(terminals.activeTerminalTab == nil || terminals.findQuery.isEmpty)

            Divider()

            Button("글자 크게") { state.preferences.adjustTerminalFontSize(by: 1) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(state.preferences.terminalFontSize >= AppPreferences.terminalFontSizeRange.upperBound)
            Button("글자 크게 (=)") { state.preferences.adjustTerminalFontSize(by: 1) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(state.preferences.terminalFontSize >= AppPreferences.terminalFontSizeRange.upperBound)
            Button("글자 작게") { state.preferences.adjustTerminalFontSize(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(state.preferences.terminalFontSize <= AppPreferences.terminalFontSizeRange.lowerBound)
            Button("기본 글자 크기") { state.preferences.terminalFontSize = AppPreferences.defaultTerminalFontSize }
                .keyboardShortcut("0", modifiers: [.command, .option])

            Divider()

            Button("다음 칸") { terminals.focusAdjacentPane(offset: 1) }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!hasSplitPanes)
            Button("이전 칸") { terminals.focusAdjacentPane(offset: -1) }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!hasSplitPanes)

            Divider()

            // 터미널 탭이 없을 때는 꺼 두어 검색창 등에서 ⌘←/⌘→(줄 처음/끝 이동)를 가로채지 않게 한다.
            // 탭이 있어도 검색창 등 글자 입력 칸에서는 줄 처음/끝 이동으로 동작한다.
            Button("다음 탭") { terminals.selectAdjacentTabOrMoveCursor(offset: 1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(terminals.tabs.isEmpty)
            Button("이전 탭") { terminals.selectAdjacentTabOrMoveCursor(offset: -1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(terminals.tabs.isEmpty)
            Button("다음 탭 (대체 키)") { terminals.selectAdjacentTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(terminals.tabs.isEmpty)
            Button("이전 탭 (대체 키)") { terminals.selectAdjacentTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(terminals.tabs.isEmpty)

            Divider()

            Button("서버 정보") { terminals.selectTab(number: 0) }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(terminals.tabs.isEmpty)
            ForEach(1...9, id: \.self) { number in
                Button("탭 \(number)") { terminals.selectTab(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                    .disabled(terminals.tabs.count < number)
            }
        }
    }

    private var hasSplitPanes: Bool {
        (terminals.activeTab?.root.paneIDs.count ?? 0) > 1
    }
}

/// 메인 창의 닫기를 가로채 숨긴다. SwiftUI가 둔 창 delegate는 그대로 두고 나머지 메시지는 넘긴다.
/// SwiftUI가 delegate를 다시 설정할 수 있어, 창이 갱신될 때마다 다시 확인한다.
final class MainWindowCloseInterceptor: NSObject, NSWindowDelegate {
    private weak var original: NSWindowDelegate?

    func install(on window: NSWindow) {
        guard window.delegate !== self else { return }
        original = window.delegate
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if original?.windowShouldClose?(sender) == false { return false }
        sender.orderOut(nil)
        return false
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }
}
