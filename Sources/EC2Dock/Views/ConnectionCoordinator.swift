import AppKit
import EC2DockCore
import Observation
import SwiftUI

/// 서버 목록(더블클릭·Return·우클릭)과 상세 화면이 함께 쓰는 접속 흐름.
/// Production 확인 창, 접속 설정 시트, 목록에서 난 오류 알림은 ContentView가 한 번만 띄운다.
@MainActor
@Observable
final class ConnectionCoordinator {
    enum Source {
        case list
        case detail
    }

    /// 터미널 실행이 실패했을 때 대체 실행(FR-015)에 쓰는 마지막 시도
    struct Attempt {
        let target: ConnectionTarget
        let confirmed: Bool
        let terminal: TerminalApp
    }

    struct Feedback {
        enum Kind {
            case success(String)
            case failure(ConnectionError)
        }

        let kind: Kind
        let attempt: Attempt?
    }

    struct PendingConfirmation {
        enum Action {
            case connect
            /// SSH 명령 복사 (복사한 명령으로 바로 운영 서버에 접속할 수 있으므로 같은 확인을 거친다)
            case copyCommand
            /// 파일 탭(SFTP) 열기
            case openFiles
        }

        let target: ConnectionTarget
        let terminal: TerminalApp?
        let source: Source
        var action: Action = .connect
    }

    /// 여러 서버를 한 번에 열 때 배치
    enum BatchLayout {
        /// 서버마다 탭 하나 (외부 터미널은 서버마다 창·탭 하나)
        case tabs
        /// 한 탭에 바둑판으로 나눠서 (내장 터미널)
        case split
    }

    /// 여러 서버 접속 전에 한 번 받는 확인 (운영 서버가 섞였거나 많이 열 때)
    struct PendingBatch {
        let targets: [ConnectionTarget]
        /// 접속 준비에서 이미 실패한 서버
        let failures: [BatchFailure]
        let layout: BatchLayout
        let terminal: TerminalApp?
        var productionNames: [String] {
            targets.filter(\.profile.isProduction).map(\.profile.displayName)
        }
    }

    struct BatchFailure {
        let profileID: String
        let name: String
        let reason: String
    }

    /// 이보다 많이 열면 한 번 확인한다.
    static let batchConfirmationThreshold = 10

    /// 목록에서 시작한 동작의 오류 (상세 화면이 보이지 않을 수 있어 알림으로 보여준다)
    struct ListAlert {
        let profileID: String
        let title: String
        let message: String
        let attempt: Attempt?
    }

    private let state: AppState
    private let terminals: TerminalSessionStore

    private(set) var connectingIDs: Set<String> = []
    private(set) var feedback: [String: Feedback] = [:]
    var pendingConfirmation: PendingConfirmation?
    var pendingBatch: PendingBatch?
    /// 접속 설정 시트를 열 서버
    var editingProfileID: String?
    var listAlert: ListAlert?

    init(state: AppState, terminals: TerminalSessionStore) {
        self.state = state
        self.terminals = terminals
    }

    func defaultTerminal(for profileID: String) -> TerminalApp {
        TerminalApp(rawValue: state.localSettings(for: profileID).terminalIdentifier) ?? .iTerm2
    }

    // MARK: 접속

    /// `terminal`이 nil이면 서버 설정의 터미널로 연다.
    func connect(profileID: String, terminal: TerminalApp?, source: Source) async {
        // 터미널이 늦게 열려 다시 누르거나 더블클릭이 겹쳐도 한 번만 접속한다.
        guard !connectingIDs.contains(profileID), pendingConfirmation?.target.profile.id != profileID else { return }
        feedback[profileID] = nil
        do {
            let target = try state.prepareConnection(for: profileID)
            if state.requiresProductionConfirmation(for: target.profile) {
                pendingConfirmation = PendingConfirmation(target: target, terminal: terminal, source: source)
            } else {
                await perform(target, confirmed: false, terminal: terminal, source: source)
            }
        } catch {
            report(.failure(error), attempt: nil, profileID: profileID, source: source)
        }
    }

    // MARK: 여러 서버 접속

    /// 고른 서버들을 한 번에 연다. 접속할 수 없는 서버는 건너뛰고 끝에 한 번에 알린다.
    /// 운영 서버가 섞여 있거나 너무 많으면 한 번만 확인받는다.
    func connect(profileIDs: [String], layout: BatchLayout, terminal: TerminalApp? = nil) async {
        var targets: [ConnectionTarget] = []
        var failures: [BatchFailure] = []
        for id in profileIDs where !connectingIDs.contains(id) {
            do {
                targets.append(try state.prepareConnection(for: id))
            } catch {
                failures.append(BatchFailure(profileID: id, name: state.profile(id: id)?.displayName ?? id,
                                             reason: TerminalErrorText.describe(error)))
            }
        }
        // 한 탭에 나누는 것은 내장 터미널에서만 할 수 있다.
        let app: TerminalApp? = layout == .split ? .embedded : terminal
        let batch = PendingBatch(targets: targets, failures: failures, layout: layout, terminal: app)
        guard !targets.isEmpty else {
            reportBatch(failures: failures)
            return
        }
        let needsProduction = targets.contains { state.requiresProductionConfirmation(for: $0.profile) }
        if needsProduction || targets.count > Self.batchConfirmationThreshold {
            pendingBatch = batch
        } else {
            await run(batch, confirmed: false)
        }
    }

    func confirmPendingBatch() {
        guard let batch = pendingBatch else { return }
        pendingBatch = nil
        Task { await run(batch, confirmed: true) }
    }

    private func run(_ batch: PendingBatch, confirmed: Bool) async {
        // 확인 창을 거쳤다면 건너뛴 서버는 이미 알렸다.
        var failures = confirmed ? [] : batch.failures
        var sessions: [EmbeddedTerminalSession] = []
        for target in batch.targets {
            let profileID = target.profile.id
            let app = batch.terminal ?? TerminalApp(rawValue: target.settings.terminalIdentifier) ?? .iTerm2
            guard !connectingIDs.contains(profileID) else { continue }
            connectingIDs.insert(profileID)
            defer { connectingIDs.remove(profileID) }
            feedback[profileID] = nil
            do {
                switch try await state.connect(target, productionConfirmed: confirmed, terminal: app) {
                case .external(let message):
                    feedback[profileID] = Feedback(kind: .success(message), attempt: nil)
                case .embedded(let session):
                    sessions.append(session)
                }
            } catch {
                let connectionError = (error as? ConnectionError) ?? .launchFailed(error.localizedDescription)
                feedback[profileID] = Feedback(kind: .failure(connectionError), attempt: nil)
                failures.append(BatchFailure(profileID: profileID, name: target.profile.displayName,
                                             reason: TerminalErrorText.describe(connectionError)))
            }
        }
        switch batch.layout {
        case .tabs: sessions.forEach(terminals.open)
        case .split: terminals.openGrid(sessions)
        }
        // 한 번에 연 탭들은 동시 입력 대상으로 미리 골라 둔다 (켜는 것은 사용자가 한다).
        terminals.preselectBroadcastTargets(sessions.compactMap { terminals.tab(containing: $0.id)?.id })
        reportBatch(failures: failures)
    }

    /// 실패한 서버를 한 번에 알린다. "접속 설정 열기"는 첫 번째 서버의 설정을 연다.
    private func reportBatch(failures: [BatchFailure]) {
        guard let first = failures.first else { return }
        listAlert = ListAlert(
            profileID: first.profileID,
            title: "서버 \(failures.count)대에 접속하지 못했습니다",
            message: failures.map { "• \($0.name): \($0.reason)" }.joined(separator: "\n"),
            attempt: nil)
    }

    func confirmPending() {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        switch pending.action {
        case .copyCommand:
            copy(pending.target, profileID: pending.target.profile.id, source: pending.source)
        case .openFiles:
            showFiles(pending.target, confirmed: true, source: pending.source)
        case .connect:
            Task { await perform(pending.target, confirmed: true, terminal: pending.terminal, source: pending.source) }
        }
    }

    func perform(_ target: ConnectionTarget, confirmed: Bool, terminal: TerminalApp?, source: Source) async {
        let profileID = target.profile.id
        let app = terminal ?? TerminalApp(rawValue: target.settings.terminalIdentifier) ?? .iTerm2
        guard !connectingIDs.contains(profileID) else { return }
        connectingIDs.insert(profileID)
        defer { connectingIDs.remove(profileID) }
        do {
            switch try await state.connect(target, productionConfirmed: confirmed, terminal: app) {
            case .external(let message):
                report(.success(message), attempt: nil, profileID: profileID, source: source)
            case .embedded(let session):
                // 메인 창에 새 터미널 탭을 열고 바로 보여준다.
                terminals.open(session)
                feedback[profileID] = nil
            }
        } catch {
            let connectionError = (error as? ConnectionError) ?? .launchFailed(error.localizedDescription)
            let canFallBack: Bool
            switch connectionError {
            case .terminalUnavailable, .automationPermissionDenied, .launchFailed: canFallBack = true
            default: canFallBack = false
            }
            report(.failure(connectionError), attempt: canFallBack ? Attempt(target: target, confirmed: confirmed, terminal: app) : nil,
                   profileID: profileID, source: source)
        }
    }

    private func report(_ kind: Feedback.Kind, attempt: Attempt?, profileID: String, source: Source) {
        feedback[profileID] = Feedback(kind: kind, attempt: attempt)
        guard source == .list, case .failure(let error) = kind else { return }
        listAlert = ListAlert(
            profileID: profileID,
            title: "\(state.profile(id: profileID)?.displayName ?? "서버")에 접속하지 못했습니다",
            message: TerminalErrorText.describe(error),
            attempt: attempt)
    }

    // MARK: 파일 (SFTP)

    /// 서버 파일 탭을 연다. 이미 열려 있으면 그 탭으로 간다. Production 서버는 접속과 같은 확인을 거친다.
    func openFiles(profileID: String, source: Source) async {
        if let tabID = terminals.fileTabID(for: profileID) {
            terminals.activeTabID = tabID
            return
        }
        do {
            let target = try state.prepareConnection(for: profileID)
            if state.requiresProductionConfirmation(for: target.profile) {
                pendingConfirmation = PendingConfirmation(target: target, terminal: nil, source: source, action: .openFiles)
            } else {
                showFiles(target, confirmed: false, source: source)
            }
        } catch {
            listAlert = filesAlert(profileID: profileID, error: error)
        }
    }

    private func showFiles(_ target: ConnectionTarget, confirmed: Bool, source: Source) {
        let profileID = target.profile.id
        do {
            let client = try state.fileClient(for: target, productionConfirmed: confirmed)
            var destination = "\(target.profile.sshUsername)@\(target.address ?? "")"
            if let bastion = target.bastion { destination += " (경유 \(bastion.profile.displayName))" }
            terminals.openFiles(FileBrowserModel(profileID: profileID, title: target.profile.displayName,
                                                 destination: destination, isProduction: target.profile.isProduction,
                                                 client: client))
        } catch {
            listAlert = filesAlert(profileID: profileID, error: error)
        }
    }

    private func filesAlert(profileID: String, error: any Error) -> ListAlert {
        ListAlert(profileID: profileID,
                  title: "\(state.profile(id: profileID)?.displayName ?? "서버") 파일을 열지 못했습니다",
                  message: TerminalErrorText.describe(error), attempt: nil)
    }

    // MARK: 목록 동작

    func refreshInstance(profileID: String) async {
        do {
            try await state.refreshInstance(id: profileID)
        } catch {
            listAlert = ListAlert(profileID: profileID, title: "다시 조회하지 못했습니다",
                                  message: TerminalErrorText.describe(error), attempt: nil)
        }
    }

    /// SSH 명령을 클립보드에 복사한다. 접속할 수 없는 상태면 이유를 알린다.
    /// Production 서버는 접속과 같은 확인을 거친 뒤 복사한다.
    func copyCommand(profileID: String, source: Source) {
        let target: ConnectionTarget
        do {
            target = try state.prepareConnection(for: profileID)
        } catch {
            reportCopyFailure(error, profileID: profileID, source: source)
            return
        }
        if state.requiresProductionConfirmation(for: target.profile) {
            pendingConfirmation = PendingConfirmation(target: target, terminal: nil, source: source, action: .copyCommand)
        } else {
            copy(target, profileID: profileID, source: source)
        }
    }

    private func copy(_ target: ConnectionTarget, profileID: String, source: Source) {
        do {
            Self.copy(try state.commandLine(for: target))
        } catch {
            reportCopyFailure(error, profileID: profileID, source: source)
        }
    }

    private func reportCopyFailure(_ error: any Error, profileID: String, source: Source) {
        if source == .list {
            listAlert = ListAlert(profileID: profileID, title: "명령을 만들 수 없습니다",
                                  message: TerminalErrorText.describe(error), attempt: nil)
        } else {
            feedback[profileID] = Feedback(kind: .failure((error as? ConnectionError) ?? .launchFailed("")), attempt: nil)
        }
    }

    @discardableResult
    func copyCommand(for attempt: Attempt) -> Bool {
        guard let command = try? state.commandLine(for: attempt.target) else { return false }
        Self.copy(command)
        return true
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
