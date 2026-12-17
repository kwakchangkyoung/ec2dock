import Foundation

/// 분할 방향
public enum SplitAxis: Sendable {
    /// 좌우로 나란히
    case horizontal
    /// 위아래로
    case vertical
}

/// 터미널 탭 안의 분할 배치. 잎(pane)은 세션 ID다.
public indirect enum PaneNode: Identifiable, Equatable, Sendable {
    case pane(UUID)
    case split(id: UUID, axis: SplitAxis, children: [PaneNode])

    public var id: UUID {
        switch self {
        case .pane(let id): id
        case .split(let id, _, _): id
        }
    }

    /// 화면 순서(왼쪽→오른쪽, 위→아래)의 세션 ID
    public var paneIDs: [UUID] {
        switch self {
        case .pane(let id): [id]
        case .split(_, _, let children): children.flatMap(\.paneIDs)
        }
    }

    /// `target` 옆에 `newPane`을 넣는다. 같은 방향 분할 안이면 형제로 추가해 균등하게 나눈다.
    public func inserting(_ newPane: UUID, besides target: UUID, axis: SplitAxis) -> PaneNode {
        switch self {
        case .pane(let id):
            guard id == target else { return self }
            return .split(id: UUID(), axis: axis, children: [.pane(id), .pane(newPane)])
        case .split(let id, let splitAxis, let children):
            if splitAxis == axis, let index = children.firstIndex(of: .pane(target)) {
                var updated = children
                updated.insert(.pane(newPane), at: index + 1)
                return .split(id: id, axis: splitAxis, children: updated)
            }
            return .split(id: id, axis: splitAxis,
                          children: children.map { $0.inserting(newPane, besides: target, axis: axis) })
        }
    }

    /// 여러 칸을 바둑판으로 배치한다 (여러 서버를 한 탭에 나눠서 열 때).
    /// 열 수는 칸 수의 제곱근을 올림한 값이고, 왼쪽 열부터 위에서 아래로 채운다.
    /// 예: 2칸 → 좌우, 3칸 → [2, 1], 4칸 → 2×2, 5칸 → [2, 2, 1]. 칸이 없으면 nil.
    public static func grid(_ ids: [UUID]) -> PaneNode? {
        guard let first = ids.first else { return nil }
        guard ids.count > 1 else { return .pane(first) }
        let columnCount = Int(Double(ids.count).squareRoot().rounded(.up))
        let rowsPerColumn = Int((Double(ids.count) / Double(columnCount)).rounded(.up))
        let columns: [PaneNode] = stride(from: 0, to: ids.count, by: rowsPerColumn).map { start in
            let column = ids[start..<min(start + rowsPerColumn, ids.count)].map { PaneNode.pane($0) }
            return column.count == 1 ? column[0] : .split(id: UUID(), axis: .vertical, children: column)
        }
        return columns.count == 1 ? columns[0] : .split(id: UUID(), axis: .horizontal, children: columns)
    }

    /// 칸을 제거한다. 자식이 하나만 남은 분할은 그 자식으로 접는다. 모두 사라지면 nil.
    public func removing(_ target: UUID) -> PaneNode? {
        switch self {
        case .pane(let id):
            return id == target ? nil : self
        case .split(let id, let axis, let children):
            let remaining = children.compactMap { $0.removing(target) }
            switch remaining.count {
            case 0: return nil
            case 1: return remaining[0]
            default: return .split(id: id, axis: axis, children: remaining)
            }
        }
    }

    public func replacing(_ old: UUID, with new: UUID) -> PaneNode {
        switch self {
        case .pane(let id):
            return id == old ? .pane(new) : self
        case .split(let id, let axis, let children):
            return .split(id: id, axis: axis, children: children.map { $0.replacing(old, with: new) })
        }
    }
}

/// 세션 탭 하나: 분할 배치와 포커스된 칸
public struct TerminalTabLayout: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        /// 내장 터미널 (분할 가능)
        case terminal
        /// 서버 파일(SFTP) 화면. 칸은 하나다.
        case files
    }

    public let id: UUID
    public let kind: Kind
    public var root: PaneNode
    public var focusedPaneID: UUID

    public init(id: UUID = UUID(), firstPane: UUID, kind: Kind = .terminal) {
        self.id = id
        self.kind = kind
        self.root = .pane(firstPane)
        self.focusedPaneID = firstPane
    }

    public func contains(_ paneID: UUID) -> Bool {
        root.paneIDs.contains(paneID)
    }

    /// 포커스를 화면 순서로 `offset`만큼 옮긴다 (끝에서는 반대쪽으로 돈다).
    public func pane(after paneID: UUID, offset: Int) -> UUID {
        let ids = root.paneIDs
        guard let index = ids.firstIndex(of: paneID), !ids.isEmpty else { return ids.first ?? paneID }
        return ids[((index + offset) % ids.count + ids.count) % ids.count]
    }
}

/// 탭 이동 (터미널 탭과 파일 탭을 함께 센다)
public enum TerminalTabNavigation {
    /// 세션 탭끼리 `offset`만큼 이동한다 (끝에서는 반대쪽으로 돈다).
    /// "서버 정보"(nil)는 순환에 넣지 않는다 — 지나갈 때마다 화면 구성이 바뀌기 때문이다(⌘0으로 이동).
    /// 서버 정보에서 시작하면 앞으로는 첫 탭, 뒤로는 마지막 탭으로 간다. 탭이 없으면 nil.
    public static func adjacent(to current: UUID?, offset: Int, tabs: [UUID]) -> UUID? {
        guard !tabs.isEmpty else { return nil }
        guard let current, let index = tabs.firstIndex(of: current) else {
            return offset >= 0 ? tabs.first : tabs.last
        }
        return tabs[((index + offset) % tabs.count + tabs.count) % tabs.count]
    }

    /// ⌘1~⌘9: n번째 터미널 탭, ⌘0: 서버 정보. 없는 번호면 nil을 돌려주고 이동하지 않는다.
    public static func tab(number: Int, tabs: [UUID]) -> UUID?? {
        if number == 0 { return .some(nil) }
        guard tabs.indices.contains(number - 1) else { return nil }
        return .some(tabs[number - 1])
    }

    /// 탭 우클릭 메뉴로 한 번에 닫을 범위
    public enum CloseScope: Sendable {
        /// 이 탭을 뺀 나머지
        case others
        /// 이 탭 오른쪽의 탭들
        case right
        /// 모든 탭
        case all
    }

    /// `tab`을 기준으로 `scope`에 드는 탭들 (탭 순서대로). 기준 탭이 없으면 빈 배열.
    public static func tabs(_ scope: CloseScope, from tab: UUID, in tabs: [UUID]) -> [UUID] {
        guard let index = tabs.firstIndex(of: tab) else { return [] }
        switch scope {
        case .others: return tabs.filter { $0 != tab }
        case .right: return Array(tabs[(index + 1)...])
        case .all: return tabs
        }
    }

    /// 드래그한 탭을 `target` 자리로 옮긴 순서. 오른쪽으로 끌면 target 뒤, 왼쪽으로 끌면 target 앞에 놓인다.
    /// 둘 중 하나라도 없거나 같으면 그대로 돌려준다.
    public static func moving(_ tab: UUID, to target: UUID, in tabs: [UUID]) -> [UUID] {
        guard tab != target, let from = tabs.firstIndex(of: tab), let to = tabs.firstIndex(of: target) else { return tabs }
        var result = tabs
        result.remove(at: from)
        result.insert(tab, at: to)
        return result
    }
}
