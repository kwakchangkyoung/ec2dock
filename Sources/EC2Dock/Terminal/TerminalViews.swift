import AppKit
import EC2DockCore
import SwiftTerm
import SwiftUI

/// 메인 창의 상세 영역. 열린 터미널이 있으면 위에 탭 막대를 두고
/// "서버 정보"와 각 터미널 탭(분할 가능) 사이를 오간다.
struct DetailArea: View {
    @Environment(AppState.self) private var state
    @Environment(TerminalSessionStore.self) private var terminals
    let selectedServerIDs: Set<String>

    var body: some View {
        VStack(spacing: 0) {
            if !terminals.tabs.isEmpty {
                SessionTabBar()
                Divider()
            }
            if terminals.isBroadcastActive {
                BroadcastBanner()
            }
            if let tab = terminals.activeTab {
                if tab.kind == .files, let model = terminals.fileBrowser(id: tab.focusedPaneID) {
                    FileBrowserView(model: model)
                        .id(tab.id)
                } else {
                    TerminalTabView(tabID: tab.id)
                        .id(tab.id)
                }
            } else if selectedServerIDs.count > 1 {
                MultiSelectionView(profileIDs: selectedServerIDs)
            } else if let id = selectedServerIDs.first, let item = state.item(id: id) {
                ServerDetailView(item: item)
                    .id(item.id)
            } else {
                ContentUnavailableView("서버를 선택하세요", systemImage: "server.rack")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 탭 막대는 늘 위에 붙인다. 안내 화면처럼 내용이 작아도 화면 가운데로 몰리지 않게 한다.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - 탭 막대

private struct SessionTabBar: View {
    @Environment(TerminalSessionStore.self) private var terminals
    @Environment(ConnectionCoordinator.self) private var connections
    @ViewState private var pendingCloseTab: TerminalTabLayout?
    /// 한 번에 닫으려는 탭들 (연결 중인 탭이 섞여 있어 확인을 기다리는 중)
    @ViewState private var pendingCloseTabIDs: [UUID]?
    /// 탭 막대에서 끌고 있는 탭
    @ViewState private var draggingTabID: UUID?
    /// 탭마다 탭 막대 안의 위치 (끌어서 옮길 자리를 찾는 데 쓴다)
    @ViewState private var tabFrames: [UUID: CGRect] = [:]
    private static let tabSpace = "sessionTabBar"

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    TabButton(isSelected: terminals.activeTabID == nil) {
                        terminals.activeTabID = nil
                    } label: {
                        Label("서버 정보", systemImage: "info.circle")
                    }
                    .help("서버 정보 (⌘0)")

                    ForEach(Array(terminals.tabs.enumerated()), id: \.element.id) { index, tab in
                        TabButton(isSelected: terminals.activeTabID == tab.id) {
                            terminals.activeTabID = tab.id
                        } label: {
                            SessionTabLabel(tab: tab, number: index + 1)
                        } onClose: {
                            if terminals.isTabBusy(tab) {
                                pendingCloseTab = tab
                            } else {
                                terminals.closeTab(id: tab.id)
                            }
                        }
                        .contextMenu { closeMenu(for: tab) }
                        .opacity(draggingTabID == tab.id ? 0.6 : 1)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.tabSpace)) } action: { tabFrames[tab.id] = $0 }
                        // 끌어서 순서 바꾸기: 다른 탭의 가운데를 넘으면 그 자리로 옮긴다.
                        .gesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.tabSpace))
                                .onChanged { drag(tab.id, to: $0.location.x) }
                                .onEnded { _ in draggingTabID = nil }
                        )
                    }
                }
                .coordinateSpace(.named(Self.tabSpace))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }

            // 넓게 보기는 서버 정보 탭에서도 유지되므로, 켜져 있으면 끌 수 있게 버튼을 보여준다.
            if terminals.activeTab != nil || terminals.isFocusMode {
                Divider().frame(height: 18)
                HStack(spacing: 2) {
                    if let tab = terminals.activeTerminalTab {
                        // 포커스된 칸의 서버 파일을 파일 탭으로 연다.
                        let profileID = terminals.controller(id: tab.focusedPaneID)?.session.profileID
                        Button {
                            if let profileID { Task { await connections.openFiles(profileID: profileID, source: .detail) } }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help("이 서버의 파일 열기 (SFTP)")
                        .accessibilityLabel("이 서버의 파일 열기")
                        .disabled(profileID == nil)
                        Button { terminals.showFindBar() } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .help("터미널에서 찾기 (⌘F)")
                        .accessibilityLabel("터미널에서 찾기")
                        Button { terminals.requestSplit(axis: .horizontal) } label: {
                            Image(systemName: "rectangle.split.2x1")
                        }
                        .help("좌우로 분할 (⌘D)")
                        .accessibilityLabel("좌우로 분할")
                        .disabled(!terminals.canSplit)
                        Button { terminals.requestSplit(axis: .vertical) } label: {
                            Image(systemName: "rectangle.split.1x2")
                        }
                        .help("위아래로 분할 (⇧⌘D)")
                        .accessibilityLabel("위아래로 분할")
                        .disabled(!terminals.canSplit)
                    }
                    if terminals.canBroadcast {
                        BroadcastButton()
                    }
                    Button { terminals.isFocusMode.toggle() } label: {
                        Image(systemName: terminals.isFocusMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .help(terminals.isFocusMode ? "목록 다시 보기 (⇧⌘F)" : "터미널 넓게 보기 (⇧⌘F)")
                    .accessibilityLabel(terminals.isFocusMode ? "목록 다시 보기" : "터미널 넓게 보기")
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 8)
            }
        }
        .background(.bar)
        .alert(
            "연결 중인 탭을 닫을까요?",
            isPresented: Binding(get: { pendingCloseTab != nil }, set: { if !$0 { pendingCloseTab = nil } }),
            presenting: pendingCloseTab
        ) { tab in
            Button("닫기", role: .destructive) { terminals.closeTab(id: tab.id) }
            Button("취소", role: .cancel) {}
        } message: { tab in
            if tab.kind == .files {
                Text("이 탭의 파일 전송 \(terminals.fileBrowser(id: tab.focusedPaneID)?.activeTransferCount ?? 0)개가 중단됩니다.")
            } else {
                Text("이 탭의 터미널 \(tab.root.paneIDs.count)개의 연결이 모두 종료됩니다.")
            }
        }
        .alert(
            "탭 \(pendingCloseTabIDs?.count ?? 0)개를 닫을까요?",
            isPresented: Binding(get: { pendingCloseTabIDs != nil }, set: { if !$0 { pendingCloseTabIDs = nil } }),
            presenting: pendingCloseTabIDs
        ) { ids in
            Button("닫기", role: .destructive) { terminals.closeTabs(ids: ids) }
            Button("취소", role: .cancel) {}
        } message: { ids in
            Text("연결 중이거나 파일을 전송 중인 탭 \(busyTabCount(ids))개의 연결이 모두 종료됩니다.")
        }
    }

    /// 탭 우클릭 메뉴: 이 탭 / 여러 탭 닫기
    @ViewBuilder
    private func closeMenu(for tab: TerminalTabLayout) -> some View {
        let order = terminals.tabs.map(\.id)
        let others = TerminalTabNavigation.tabs(.others, from: tab.id, in: order)
        let right = TerminalTabNavigation.tabs(.right, from: tab.id, in: order)
        let disconnected = terminals.disconnectedTabIDs
        Button("탭 닫기") { requestClose([tab.id]) }
        Divider()
        Button("다른 탭 모두 닫기") { requestClose(others) }
            .disabled(others.isEmpty)
        Button("오른쪽 탭 모두 닫기") { requestClose(right) }
            .disabled(right.isEmpty)
        Button(disconnected.isEmpty ? "연결 끊긴 탭 닫기" : "연결 끊긴 탭 닫기 (\(disconnected.count)개)") { requestClose(disconnected) }
            .disabled(disconnected.isEmpty)
        Divider()
        Button("모든 탭 닫기") { requestClose(order) }
    }

    /// 끌고 있는 탭을 포인터 아래 탭 자리로 옮긴다. 그 탭의 가운데를 넘었을 때만 옮겨,
    /// 폭이 다른 탭과 자리를 바꾼 직후 다시 되돌아가며 떨리지 않게 한다.
    private func drag(_ id: UUID, to x: CGFloat) {
        draggingTabID = id
        let order = terminals.tabs.map(\.id)
        guard let from = order.firstIndex(of: id),
              let target = order.first(where: { $0 != id && tabFrames[$0].map { $0.minX <= x && x <= $0.maxX } == true }),
              let to = order.firstIndex(of: target), let frame = tabFrames[target] else { return }
        guard to > from ? x > frame.midX : x < frame.midX else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            terminals.moveTab(id: id, to: target)
        }
    }

    /// 연결 중인 탭이 섞여 있으면 한 번 확인하고, 아니면 바로 닫는다.
    private func requestClose(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        if busyTabCount(ids) > 0 {
            pendingCloseTabIDs = ids
        } else {
            terminals.closeTabs(ids: ids)
        }
    }

    private func busyTabCount(_ ids: [UUID]) -> Int {
        terminals.tabs.filter { ids.contains($0.id) && terminals.isTabBusy($0) }.count
    }
}

private struct SessionTabLabel: View {
    @Environment(TerminalSessionStore.self) private var terminals
    let tab: TerminalTabLayout
    let number: Int

    var body: some View {
        if tab.kind == .files, let model = terminals.fileBrowser(id: tab.focusedPaneID) {
            fileLabel(model)
        } else {
            terminalLabel
        }
    }

    private func fileLabel(_ model: FileBrowserModel) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(model.title)
                .lineLimit(1)
            if model.hasActiveTransfers {
                ProgressView()
                    .controlSize(.mini)
                    .help("파일 전송 \(model.activeTransferCount)개 진행 중")
            }
            if model.isProduction {
                Text("PROD")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.red)
            }
        }
        .help(number <= 9 ? "파일 · \(model.destination) (⌘\(number))" : "파일 · \(model.destination)")
    }

    @ViewBuilder
    private var terminalLabel: some View {
        let controller = terminals.controller(id: tab.focusedPaneID)
        let paneCount = tab.root.paneIDs.count
        let anyRunning = tab.root.paneIDs.contains { terminals.controller(id: $0)?.isRunning == true }
        let anyProduction = tab.root.paneIDs.contains { terminals.controller(id: $0)?.session.isProduction == true }
        HStack(spacing: 5) {
            Circle()
                .fill(anyRunning ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
            Text(controller?.session.title ?? "터미널")
                .lineLimit(1)
            if terminals.isBroadcasting(tabID: tab.id) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.orange)
                    .help("동시 입력 중: 한 칸에 입력하면 이 탭의 모든 칸에 같이 입력됩니다")
            }
            if paneCount > 1 {
                Text("\(paneCount)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .background(Color.secondary.opacity(0.2), in: Capsule())
                    .help("분할된 터미널 \(paneCount)개")
            }
            if anyProduction {
                Text("PROD")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.red)
            }
        }
        .help(number <= 9 ? "\(controller?.session.destination ?? "") (⌘\(number))" : controller?.session.destination ?? "")
    }
}

private struct TabButton<Content: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Content
    var onClose: (() -> Void)?

    @ViewState private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            // Button 대신 탭 제스처: Button은 마우스를 붙잡아 탭을 끌어 옮길 수 없다.
            label()
                .font(.callout)
                .padding(.leading, 8)
                .padding(.trailing, onClose == nil ? 8 : 0)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { action() }

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isSelected || isHovering ? 1 : 0.4)
                .padding(.trailing, 4)
                .help("탭 닫기")
                .accessibilityLabel("탭 닫기")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : (isHovering ? Color.primary.opacity(0.06) : .clear))
        )
        .onHover { isHovering = $0 }
    }
}

extension TabButton {
    init(isSelected: Bool, action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Content) {
        self.init(isSelected: isSelected, action: action, label: label, onClose: nil)
    }

    init(isSelected: Bool, action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Content, onClose: @escaping () -> Void) {
        self.isSelected = isSelected
        self.action = action
        self.label = label
        self.onClose = onClose
    }
}

// MARK: - 터미널 탭 (분할)

/// 탭 하나의 분할 배치를 그린다. 분할 요청이 오면 같은 서버로 새 접속을 만들어 칸을 추가한다.
struct TerminalTabView: View {
    @Environment(AppState.self) private var state
    @Environment(TerminalSessionStore.self) private var terminals
    let tabID: UUID

    @ViewState private var productionSplit: (target: ConnectionTarget, request: TerminalSessionStore.SplitRequest)?
    @ViewState private var splitError: String?

    var body: some View {
        Group {
            if let tab = terminals.tabs.first(where: { $0.id == tabID }) {
                VStack(spacing: 0) {
                    if terminals.isFindBarVisible {
                        TerminalFindBar()
                        Divider()
                    }
                    PaneTreeView(node: tab.root, tab: tab)
                }
                .navigationTitle(navigationTitle(tab))
            }
        }
        .task(id: terminals.pendingSplit) {
            guard let request = terminals.pendingSplit, request.tabID == tabID else { return }
            terminals.pendingSplit = nil
            await startSplit(request)
        }
        .productionConfirmation(
            target: Binding(get: { productionSplit?.target }, set: { if $0 == nil { productionSplit = nil } }),
            accountLabel: state.accountLabel(for:)
        ) { target in
            guard let request = productionSplit?.request else { return }
            Task { await finishSplit(target, request: request, confirmed: true) }
        }
        .alert("분할하지 못했습니다", isPresented: Binding(get: { splitError != nil }, set: { if !$0 { splitError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(splitError ?? "")
        }
        .alert(
            "연결 중인 터미널을 닫을까요?",
            isPresented: Binding(get: { terminals.pendingClosePaneID != nil }, set: { if !$0 { terminals.pendingClosePaneID = nil } })
        ) {
            Button("닫기", role: .destructive) {
                if let id = terminals.pendingClosePaneID { terminals.close(id: id) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이 칸의 ssh 연결이 종료됩니다.")
        }
    }

    private func navigationTitle(_ tab: TerminalTabLayout) -> String {
        guard let session = terminals.controller(id: tab.focusedPaneID)?.session else { return "터미널" }
        return "\(session.title) — \(session.destination)"
    }

    private func startSplit(_ request: TerminalSessionStore.SplitRequest) async {
        do {
            let target = try state.prepareConnection(for: request.profileID)
            if state.requiresProductionConfirmation(for: target.profile) {
                productionSplit = (target, request)
            } else {
                await finishSplit(target, request: request, confirmed: false)
            }
        } catch {
            splitError = TerminalErrorText.describe(error)
        }
    }

    private func finishSplit(_ target: ConnectionTarget, request: TerminalSessionStore.SplitRequest, confirmed: Bool) async {
        do {
            if case .embedded(let session) = try await state.connect(target, productionConfirmed: confirmed, terminal: .embedded) {
                terminals.insertSplit(session, besides: request.paneID, axis: request.axis)
            }
        } catch {
            splitError = TerminalErrorText.describe(error)
        }
    }
}

/// 분할 트리를 재귀적으로 그린다. 칸 사이 경계는 드래그로 크기를 바꿀 수 있다.
private struct PaneTreeView: View {
    let node: PaneNode
    let tab: TerminalTabLayout

    var body: some View {
        switch node {
        case .pane(let id):
            TerminalPaneView(paneID: id, isFocused: tab.focusedPaneID == id, isSplit: tab.root.paneIDs.count > 1)
        case .split(let id, let axis, let children):
            PaneSplitView(axis: axis, children: children, tab: tab)
                .id(id)
        }
    }
}

/// 칸을 비율대로 나란히 놓는다.
/// HSplitView/VSplitView는 칸 구조가 바뀌면(예: 좌우 분할의 한쪽을 다시 위아래로 나누면)
/// 새로 만든 쪽을 최소 크기로 줄여 버려서, 비율을 직접 들고 그린다.
/// 칸 수가 바뀌면 똑같이 나누고, 경계를 드래그하면 이웃한 두 칸의 비율만 바꾼다.
private struct PaneSplitView: View {
    let axis: SplitAxis
    let children: [PaneNode]
    let tab: TerminalTabLayout

    @State private var fractions: [CGFloat] = []
    /// 드래그를 시작할 때의 비율 (드래그 중 누적 이동량을 여기에 더한다)
    @State private var dragStartFractions: [CGFloat]?

    private static let dividerThickness: CGFloat = 1
    private var minLength: CGFloat { axis == .horizontal ? 160 : 90 }

    var body: some View {
        GeometryReader { geometry in
            let total = axis == .horizontal ? geometry.size.width : geometry.size.height
            let available = max(total - Self.dividerThickness * CGFloat(children.count - 1), 0)
            let current = normalized(fractions)
            stack {
                ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                    AnyView(PaneTreeView(node: child, tab: tab))
                        .frame(width: axis == .horizontal ? available * current[index] : nil,
                               height: axis == .vertical ? available * current[index] : nil)
                    if index < children.count - 1 {
                        divider(after: index, available: available)
                    }
                }
            }
        }
        .onChange(of: children.count, initial: true) { _, count in
            fractions = Array(repeating: 1 / CGFloat(count), count: count)
        }
    }

    @ViewBuilder
    private func stack<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if axis == .horizontal {
            HStack(spacing: 0, content: content)
        } else {
            VStack(spacing: 0, content: content)
        }
    }

    private func normalized(_ values: [CGFloat]) -> [CGFloat] {
        guard values.count == children.count, values.allSatisfy({ $0 > 0 }) else {
            return Array(repeating: 1 / CGFloat(children.count), count: children.count)
        }
        let sum = values.reduce(0, +)
        return values.map { $0 / sum }
    }

    /// 보이는 선은 1pt, 잡을 수 있는 영역은 양옆으로 넓힌다.
    private func divider(after index: Int, available: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: axis == .horizontal ? Self.dividerThickness : nil,
                   height: axis == .vertical ? Self.dividerThickness : nil)
            .overlay {
                Color.clear
                    .frame(width: axis == .horizontal ? 8 : nil, height: axis == .vertical ? 8 : nil)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        let cursor: NSCursor = axis == .horizontal ? .resizeLeftRight : .resizeUpDown
                        inside ? cursor.push() : NSCursor.pop()
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartFractions ?? normalized(fractions)
                                if dragStartFractions == nil { dragStartFractions = start }
                                let delta = axis == .horizontal ? value.translation.width : value.translation.height
                                fractions = resized(start, index: index, delta: delta, available: available)
                            }
                            .onEnded { _ in dragStartFractions = nil }
                    )
            }
            .zIndex(1)
    }

    /// `index` 칸과 다음 칸 사이 경계를 `delta`만큼 옮긴다. 두 칸 모두 최소 크기 아래로는 줄이지 않는다.
    private func resized(_ start: [CGFloat], index: Int, delta: CGFloat, available: CGFloat) -> [CGFloat] {
        guard available > 0 else { return start }
        let pair = start[index] + start[index + 1]
        let minFraction = min(minLength / available, pair / 2)
        var first = start[index] + delta / available
        first = min(max(first, minFraction), pair - minFraction)
        var result = start
        result[index] = first
        result[index + 1] = pair - first
        return result
    }
}

// MARK: - 터미널 칸

struct TerminalPaneView: View {
    @Environment(AppState.self) private var state
    @Environment(TerminalSessionStore.self) private var terminals
    let paneID: UUID
    let isFocused: Bool
    let isSplit: Bool

    @ViewState private var isReconnecting = false

    private var isBroadcasting: Bool {
        terminals.tab(containing: paneID).map { terminals.isBroadcasting(tabID: $0.id) } ?? false
    }
    @ViewState private var reconnectError: String?
    @ViewState private var pendingProductionTarget: ConnectionTarget?

    var body: some View {
        if let controller = terminals.controller(id: paneID) {
            content(controller)
        }
    }

    private func content(_ controller: TerminalSessionController) -> some View {
        VStack(spacing: 0) {
            if isSplit {
                paneHeader(controller)
            }
            if controller.session.isProduction {
                Rectangle().fill(.red).frame(height: 3)
            }
            TerminalHostView(terminalView: controller.terminalView, isFocused: isFocused && !terminals.isFindBarVisible,
                             onSized: controller.startIfNeeded)
                .padding(8)
                .background(Color(nsColor: controller.backgroundColor))
            if case .exited(let code) = controller.status {
                exitBar(controller, code: code)
            }
        }
        .overlay {
            // 동시 입력 중에는 모든 칸을 주황 테두리로, 그 외 분할 중에는 포커스된 칸을 강조색 테두리로 표시한다.
            if isBroadcasting {
                Rectangle().strokeBorder(Color.orange, lineWidth: isFocused ? 3 : 2).allowsHitTesting(false)
            } else if isSplit && isFocused {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 2).allowsHitTesting(false)
            }
        }
        .productionConfirmation(target: $pendingProductionTarget, accountLabel: state.accountLabel(for:)) { target in
            Task { await finishReconnect(controller, target, confirmed: true) }
        }
    }

    private func paneHeader(_ controller: TerminalSessionController) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(controller.isRunning ? Color.green : Color.secondary)
                .frame(width: 6, height: 6)
            Text(controller.session.title).font(.caption.weight(.semibold)).lineLimit(1)
            Text(controller.session.destination).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if isBroadcasting {
                Text("동시 입력")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .background(Color.orange, in: Capsule())
            }
            Button {
                if controller.isRunning {
                    terminals.pendingClosePaneID = paneID
                } else {
                    terminals.close(id: paneID)
                }
            } label: {
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("이 칸 닫기 (⌘W)")
            .accessibilityLabel("이 칸 닫기")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(isFocused ? Color.accentColor.opacity(0.15) : Color.clear)
        .background(.bar)
        .contentShape(Rectangle())
        .onTapGesture { terminals.show(paneID: paneID) }
    }

    private func exitBar(_ controller: TerminalSessionController, code: Int32?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "stop.circle")
                Text(exitMessage(controller, code: code))
                Spacer()
                if isReconnecting {
                    ProgressView().controlSize(.small)
                }
                switch controller.session.kind {
                case .ssh:
                    Button("다시 연결") { Task { await reconnect(controller) } }
                        .disabled(isReconnecting)
                        .help("캐시된 IP로 다시 접속합니다. IP가 바뀌었다면 서버 정보에서 \"다시 조회\"를 먼저 누르세요")
                case .awsLogin(let awsProfile):
                    Button("로그인 다시 시도") { Task { await retryLogin(awsProfile) } }
                        .disabled(isReconnecting)
                }
                Button(isSplit ? "칸 닫기" : "탭 닫기") { terminals.close(id: paneID) }
            }
            if let reconnectError {
                Text(reconnectError)
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func exitMessage(_ controller: TerminalSessionController, code: Int32?) -> String {
        if case .awsLogin = controller.session.kind {
            return "로그인이 완료되지 않았습니다" + (code.map { " (종료 코드 \($0))" } ?? "")
        }
        return code.map { "세션이 종료되었습니다 (종료 코드 \($0))" } ?? "세션이 종료되었습니다"
    }

    /// 같은 칸에서 로그인 명령을 다시 실행한다. 성공 시 처리는 처음 열 때 정한 그대로 유지된다.
    private func retryLogin(_ awsProfile: String) async {
        isReconnecting = true
        reconnectError = nil
        defer { isReconnecting = false }
        do {
            terminals.replace(id: paneID, with: try await state.loginSession(for: awsProfile))
        } catch {
            reconnectError = TerminalErrorText.describe(error)
        }
    }

    private func reconnect(_ controller: TerminalSessionController) async {
        isReconnecting = true
        reconnectError = nil
        defer { isReconnecting = false }
        guard let profileID = controller.session.profileID else { return }
        do {
            let target = try state.prepareConnection(for: profileID)
            if state.requiresProductionConfirmation(for: target.profile) {
                pendingProductionTarget = target
            } else {
                await finishReconnect(controller, target, confirmed: false)
            }
        } catch {
            reconnectError = TerminalErrorText.describe(error)
        }
    }

    private func finishReconnect(_ controller: TerminalSessionController, _ target: ConnectionTarget, confirmed: Bool) async {
        do {
            if case .embedded(let session) = try await state.connect(target, productionConfirmed: confirmed, terminal: .embedded) {
                terminals.replace(id: controller.id, with: session)
            }
        } catch {
            reconnectError = TerminalErrorText.describe(error)
        }
    }
}

enum TerminalErrorText {
    static func describe(_ error: any Error) -> String {
        let localized = error as? LocalizedError
        return [localized?.errorDescription ?? "알 수 없는 오류가 발생했습니다.", localized?.recoverySuggestion]
            .compactMap { $0 }
            .joined(separator: " ")
    }
}

/// 자격 증명이 만료/없을 때 내장 터미널 탭에서 AWS CLI 로그인을 실행하는 버튼.
/// 로그인에 성공하면 탭이 닫히고 `retry`가 실행된다.
struct AWSLoginButton: View {
    @Environment(AppState.self) private var state
    @Environment(TerminalSessionStore.self) private var terminals
    let awsProfile: String
    let retry: @MainActor () async -> Void
    var onOpen: () -> Void = {}

    @ViewState private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Task { await openLogin() }
            } label: {
                Label("AWS 로그인 (\(awsProfile))", systemImage: "person.badge.key")
            }
            .help("내장 터미널에서 AWS CLI 로그인을 실행하고, 완료되면 다시 조회합니다")
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func openLogin() async {
        errorMessage = nil
        do {
            let session = try await state.loginSession(for: awsProfile)
            terminals.openLogin(session, isLoggedIn: { [state, awsProfile] in await state.isLoggedIn(awsProfile: awsProfile) },
                                onSuccess: retry)
            onOpen()
        } catch {
            errorMessage = TerminalErrorText.describe(error)
        }
    }
}

/// 보관소가 소유한 터미널 뷰를 화면에 붙인다.
/// 화면에서 빠질 때는 떼어내기만 하고 프로세스는 종료하지 않는다.
/// 붙을 때와 포커스된 칸이 될 때만 키보드 입력을 받도록 first responder로 만든다.
/// (화면이 갱신될 때마다 포커스를 가져오면 찾기 막대나 검색창에 입력하는 중에 포커스를 빼앗는다.)
struct TerminalHostView: NSViewRepresentable {
    let terminalView: LocalProcessTerminalView
    var isFocused = true
    /// 칸 크기가 처음 정해지면 부른다 (프로세스 시작)
    var onSized: (() -> Void)?

    final class Coordinator {
        var wasFocused = false
        /// 이 칸이 지금 붙이려는 터미널 뷰 (칸이 다른 터미널에 재사용되면 바뀐다)
        weak var terminalView: LocalProcessTerminalView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = TerminalContainerView()
        claim(container, context: context)
        attach(to: container)
        context.coordinator.wasFocused = isFocused
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if context.coordinator.terminalView !== terminalView {
            claim(container, context: context)
            attach(to: container)
        } else if terminalView.superview == nil, let owner = Self.owner(of: terminalView), owner === container {
            attach(to: container)
        } else if isFocused && !context.coordinator.wasFocused {
            focusIfNeeded()
        }
        context.coordinator.wasFocused = isFocused
    }

    /// 분할이 합쳐지거나 탭을 옮기면 SwiftUI는 같은 터미널을 새 칸에 붙인 뒤 이전 칸을 정리한다.
    /// 이전 칸이 터미널을 떼어내기만 하면 화면이 비고 키 입력도 받지 못하므로,
    /// 떼어낸 터미널은 아직 살아 있는 가장 최근 칸에 다시 붙인다.
    static func dismantleNSView(_ container: NSView, coordinator: Coordinator) {
        guard let view = coordinator.terminalView else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        release(container, from: view)
        if view.superview === container {
            let hadFocus = container.window?.firstResponder === view
            view.removeFromSuperview()
            if let owner = owner(of: view) {
                owner.addSubview(view)
                (owner as? TerminalContainerView)?.fitTerminal()
                view.needsDisplay = true
                if hadFocus { owner.window?.makeFirstResponder(view) }
            }
        }
    }

    private func attach(to container: NSView) {
        // 칸이 다른 터미널에 재사용된 경우 이전 터미널은 떼어낸다.
        for subview in container.subviews where subview !== terminalView { subview.removeFromSuperview() }
        terminalView.removeFromSuperview()
        // 크기는 TerminalContainerView가 맞춘다. 막 만든 칸은 아직 0×0이라 여기서 크기를 넣지 않는다.
        terminalView.autoresizingMask = []
        (container as? TerminalContainerView)?.onSized = onSized
        container.addSubview(terminalView)
        (container as? TerminalContainerView)?.fitTerminal()
        terminalView.needsDisplay = true
        focusIfNeeded()
    }

    // MARK: 터미널별 칸 목록 (나중에 만든 칸이 우선)

    private static var containers: [ObjectIdentifier: [WeakContainer]] = [:]

    private struct WeakContainer {
        weak var view: NSView?
    }

    private func claim(_ container: NSView, context: Context) {
        if let previous = context.coordinator.terminalView, previous !== terminalView {
            Self.release(container, from: previous)
        }
        context.coordinator.terminalView = terminalView
        let key = ObjectIdentifier(terminalView)
        var list = (Self.containers[key] ?? []).filter { $0.view != nil && $0.view !== container }
        list.append(WeakContainer(view: container))
        Self.containers[key] = list
    }

    private static func release(_ container: NSView, from view: LocalProcessTerminalView) {
        let key = ObjectIdentifier(view)
        let list = (containers[key] ?? []).filter { $0.view != nil && $0.view !== container }
        containers[key] = list.isEmpty ? nil : list
    }

    /// 이 터미널을 붙일 칸: 아직 살아 있는 칸 중 가장 나중에 만든 칸
    private static func owner(of view: LocalProcessTerminalView) -> NSView? {
        containers[ObjectIdentifier(view)]?.last(where: { $0.view != nil })?.view
    }

    private func focusIfNeeded() {
        guard isFocused else { return }
        let view = terminalView
        DispatchQueue.main.async {
            if let window = view.window, window.firstResponder !== view {
                window.makeFirstResponder(view)
            }
        }
    }
}

/// 터미널 뷰를 담는 칸. 크기가 정해지기 전(0×0)에는 터미널 크기를 바꾸지 않는다.
/// SwiftTerm은 크기가 바뀔 때마다 열·행을 다시 계산하고 줄을 다시 배치(reflow)한다.
/// 탭을 옮겨 새 칸에 붙을 때 0×0을 그대로 넣으면 최소 크기(2열)로 줄었다가 원래 크기로 돌아오면서
/// 화면 글자가 겹치거나 사라지고, 서버에도 창 크기 변경 신호가 연달아 가 프롬프트가 엉뚱한 줄에 다시 그려진다.
///
/// 칸을 처음 맞춘 뒤의 크기 변경(경계 드래그, 창 크기 조절)은 멈출 때까지 기다렸다가 한 번만 반영한다.
/// 드래그 중 크기를 바로 바꾸면 열 수가 바뀔 때마다 SwiftTerm이 출력된 줄을 다시 배치하고
/// 서버 셸도 프롬프트를 다시 그려, 그 조각들이 겹쳐 글자가 깨져 보인다.
final class TerminalContainerView: NSView {
    /// 크기가 정해져 터미널을 맞춘 뒤 부른다
    var onSized: (() -> Void)?
    /// 이 칸에서 터미널 크기를 한 번이라도 맞췄는지 (처음 한 번은 바로 맞춘다)
    private var hasFitted = false
    private var pendingFit: DispatchWorkItem?
    private static let resizeDelay: TimeInterval = 0.15

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // 크기 반영을 미루는 동안 터미널이 칸 밖으로 넘쳐 그려지지 않게 한다.
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard hasFitted else {
            fitTerminal()
            return
        }
        pendingFit?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fitTerminal() }
        pendingFit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeDelay, execute: work)
    }

    func fitTerminal() {
        pendingFit?.cancel()
        pendingFit = nil
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
        if !subviews.isEmpty {
            hasFitted = true
            onSized?()
        }
    }
}

// MARK: - Production 확인 (상세 화면과 다시 연결에서 공용)

extension View {
    func productionConfirmation(target: Binding<ConnectionTarget?>, accountLabel: @escaping (String) -> String,
                                title: String = "Production 서버에 접속합니다", confirmLabel: String = "접속",
                                onConfirm: @escaping (ConnectionTarget) -> Void) -> some View {
        alert(
            title,
            isPresented: Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } }),
            presenting: target.wrappedValue
        ) { target in
            Button(confirmLabel, role: .destructive) { onConfirm(target) }
            Button("취소", role: .cancel) {}
        } message: { target in
            if target.profile.isManual {
                Text("""
                서버: \(target.profile.displayName)
                환경: \(target.profile.environment)
                호스트: \(target.profile.host ?? target.address ?? "-")
                접속 주소: \(target.address ?? "-")
                """)
            } else {
                let fetchedInfo = target.instance.map { " (\($0.lastFetchedAt.formatted(.relative(presentation: .named))) 조회)" } ?? ""
                Text("""
                서버: \(target.profile.displayName)
                환경: \(target.profile.environment)
                계정: \(accountLabel(target.profile.accountID)) (\(target.profile.accountID))
                리전: \(target.profile.region)
                인스턴스: \(target.profile.instanceID)
                접속 주소: \(target.address ?? "-")\(fetchedInfo)
                """)
            }
        }
    }
}

// MARK: - 찾기 막대

/// 포커스된 칸의 출력에서 찾는다. Return: 다음, ⇧Return: 이전, Esc: 닫기
private struct TerminalFindBar: View {
    @Environment(TerminalSessionStore.self) private var terminals
    @FocusState private var isFieldFocused: Bool
    @ViewState private var notFound = false

    var body: some View {
        @Bindable var terminals = terminals
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("터미널에서 찾기", text: $terminals.findQuery)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .focused($isFieldFocused)
                .onSubmit { search(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onExitCommand { terminals.hideFindBar() }
            Button { search(backwards: true) } label: { Image(systemName: "chevron.up") }
                .help("이전 결과 (⇧⌘G)")
                .accessibilityLabel("이전 결과")
            Button { search(backwards: false) } label: { Image(systemName: "chevron.down") }
                .help("다음 결과 (⌘G)")
                .accessibilityLabel("다음 결과")
            if notFound {
                Text("결과 없음").font(.caption).foregroundStyle(.orange)
            }
            Spacer()
            Button("완료") { terminals.hideFindBar() }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.bar)
        .onAppear { isFieldFocused = true }
        .onChange(of: terminals.findQuery) { notFound = false }
    }

    private func search(backwards: Bool) {
        notFound = !terminals.findQuery.isEmpty && !terminals.find(backwards: backwards)
    }
}

// MARK: - 동시 입력

/// 탭 막대의 동시 입력 버튼: 누르면 대상 탭을 고르고 켜고 끄는 창을 연다.
private struct BroadcastButton: View {
    @Environment(TerminalSessionStore.self) private var terminals
    @ViewState private var showsTargets = false

    var body: some View {
        Button { showsTargets = true } label: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(terminals.isBroadcastActive ? Color.orange : Color.primary)
        }
        .help(terminals.isBroadcastActive ? "동시 입력 중 · 대상 탭 고르기 (⌥⌘I로 끄기)" : "동시 입력 (⌥⌘I)")
        .accessibilityLabel("동시 입력")
        .popover(isPresented: $showsTargets, arrowEdge: .bottom) {
            BroadcastTargetsView()
        }
    }
}

/// 동시 입력 대상 탭 고르기
struct BroadcastTargetsView: View {
    @Environment(TerminalSessionStore.self) private var terminals

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("동시 입력", isOn: Binding(get: { terminals.isBroadcastActive },
                                           set: { terminals.setBroadcastActive($0) }))
                .toggleStyle(.switch)
                .font(.headline)
            Text("고른 탭의 모든 칸에 같은 키 입력과 붙여넣기가 들어갑니다. 대상이 아닌 탭에서 입력하면 그 탭에만 들어갑니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text("대상 탭").font(.subheadline.weight(.semibold))
                Spacer()
                Button("모두") { terminals.terminalTabs.forEach { terminals.setBroadcastTarget(tabID: $0.id, included: true) } }
                    .buttonStyle(.link)
                Button("지우기") { terminals.terminalTabs.forEach { terminals.setBroadcastTarget(tabID: $0.id, included: false) } }
                    .buttonStyle(.link)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(terminals.terminalTabs) { tab in
                        Toggle(isOn: Binding(get: { terminals.isBroadcastTarget(tabID: tab.id) },
                                             set: { terminals.setBroadcastTarget(tabID: tab.id, included: $0) })) {
                            targetLabel(tab)
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
        }
        .padding(14)
        .frame(width: 320)
    }

    private func targetLabel(_ tab: TerminalTabLayout) -> some View {
        let sessions = tab.root.paneIDs.compactMap { terminals.controller(id: $0)?.session }
        let names = sessions.map(\.title).joined(separator: ", ")
        return HStack(spacing: 6) {
            Text(names.isEmpty ? "터미널" : names).lineLimit(1)
            if sessions.count > 1 {
                Text("\(sessions.count)칸").font(.caption2).foregroundStyle(.secondary)
            }
            if sessions.contains(where: \.isProduction) {
                Text("PROD").font(.caption2.weight(.bold)).foregroundStyle(.red)
            }
        }
    }
}

/// 동시 입력이 켜져 있는 동안 탭 막대 아래에 늘 보이는 주황 막대.
/// 다른 탭은 화면에 보이지 않으므로 어디에 입력이 들어가는지 놓치지 않게 한다.
private struct BroadcastBanner: View {
    @Environment(TerminalSessionStore.self) private var terminals
    @ViewState private var showsTargets = false

    var body: some View {
        let targetTabs = terminals.terminalTabs.filter { terminals.isBroadcastTarget(tabID: $0.id) }.count
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
            Text("동시 입력 중 · 탭 \(targetTabs)개 · 세션 \(terminals.broadcastSessionCount)개")
                .fontWeight(.semibold)
            if let tab = terminals.activeTerminalTab, !terminals.isBroadcastTarget(tabID: tab.id) {
                Text("(지금 탭은 대상이 아님)").opacity(0.85)
            }
            Spacer()
            Button("대상 고르기…") { showsTargets = true }
                .buttonStyle(.borderless)
                .popover(isPresented: $showsTargets, arrowEdge: .bottom) { BroadcastTargetsView() }
            Button("끄기") { terminals.setBroadcastActive(false) }
                .buttonStyle(.borderless)
        }
        .font(.caption)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange)
    }
}
