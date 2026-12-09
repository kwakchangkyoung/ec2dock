import EC2DockCore
import SwiftUI

/// 서버를 여러 대 골랐을 때 오른쪽 화면: 한 번에 접속하기
struct MultiSelectionView: View {
    @Environment(AppState.self) private var state
    @Environment(ConnectionCoordinator.self) private var connections
    let profileIDs: Set<String>
    @ViewState private var newCollectionMembers: [String]?

    /// 이름 순서대로 (여는 탭·칸 순서)
    private var profiles: [ServerProfile] {
        state.profiles.filter { profileIDs.contains($0.id) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        let profiles = profiles
        let ids = profiles.map(\.id)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("서버 \(profiles.count)대 선택됨")
                    .font(.title2.weight(.semibold))
                Spacer()
            }
            HStack(spacing: 8) {
                Button {
                    Task { await connections.connect(profileIDs: ids, layout: .tabs) }
                } label: {
                    Label("각각 탭으로 접속", systemImage: "rectangle.stack")
                }
                .buttonStyle(.borderedProminent)
                .help("서버마다 터미널을 하나씩 엽니다 (각 서버의 기본 터미널)")
                Button {
                    Task { await connections.connect(profileIDs: ids, layout: .split) }
                } label: {
                    Label("한 탭에 나눠서 접속", systemImage: "rectangle.split.2x2")
                }
                .help("내장 터미널 한 탭을 바둑판으로 나눠 엽니다")
                Spacer()
            }
            Text("접속할 수 없는 서버(중지됨·IP 없음 등)는 건너뛰고 끝에 알려 드립니다. 운영 서버가 섞여 있거나 \(ConnectionCoordinator.batchConfirmationThreshold)대보다 많으면 한 번 확인합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)

            List(profiles) { profile in
                HStack(spacing: 8) {
                    Text(profile.displayName)
                    if profile.isProduction {
                        Text("PROD").font(.caption2.weight(.bold)).foregroundStyle(.red)
                    }
                    Spacer()
                    if let reason = state.connectionBlockingReason(for: profile.id) {
                        Label(TerminalErrorText.describe(reason), systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                }
            }
            .listStyle(.bordered)

            HStack {
                CollectionMembershipMenu(profileIDs: ids) { newCollectionMembers = ids }
                    .fixedSize()
                Spacer()
            }
        }
        .padding(20)
        .sheet(isPresented: Binding(get: { newCollectionMembers != nil }, set: { if !$0 { newCollectionMembers = nil } })) {
            CollectionEditorView(editing: nil, addingProfileIDs: newCollectionMembers ?? [])
        }
    }
}

/// 여러 서버를 골랐을 때 우클릭 메뉴
struct MultiServerMenu: View {
    @Environment(ConnectionCoordinator.self) private var connections
    let profileIDs: [String]
    let onCreateCollection: () -> Void

    var body: some View {
        Button("\(profileIDs.count)대 접속 (서버마다 탭)") {
            Task { await connections.connect(profileIDs: profileIDs, layout: .tabs) }
        }
        Button("\(profileIDs.count)대를 한 탭에 나눠서 접속") {
            Task { await connections.connect(profileIDs: profileIDs, layout: .split) }
        }
        Menu("다른 터미널로 접속") {
            ForEach(TerminalApp.allCases) { app in
                Button(app.displayName) {
                    Task { await connections.connect(profileIDs: profileIDs, layout: .tabs, terminal: app) }
                }
            }
        }
        Divider()
        CollectionMembershipMenu(profileIDs: profileIDs, onCreateNew: onCreateCollection)
    }
}
