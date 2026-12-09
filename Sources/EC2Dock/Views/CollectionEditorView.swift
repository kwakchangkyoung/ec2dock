import EC2DockCore
import SwiftUI

/// 서버 모음 만들기·편집 시트: 이름과 아이콘
struct CollectionEditorView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    /// 편집할 모음. nil이면 새로 만든다.
    let editing: ServerCollection?
    /// 새로 만든 뒤 이 서버들을 바로 넣는다 (서버 우클릭 > 모음 > 새 모음…)
    var addingProfileIDs: [String] = []

    @ViewState private var name = ""
    @ViewState private var symbolName = ServerCollection.defaultSymbol
    @ViewState private var didLoad = false

    private var isValid: Bool { ServerCollection.validatedName(name) != nil }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("이름", text: $name, prompt: Text("예: A업체"))
                    if name.trimmingCharacters(in: .whitespacesAndNewlines).count > ServerCollection.maxNameLength {
                        Text("이름은 \(ServerCollection.maxNameLength)자까지 쓸 수 있습니다.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Section("아이콘") {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 8), count: 8), spacing: 8) {
                        ForEach(ServerCollection.symbolChoices, id: \.self) { symbol in
                            Button {
                                symbolName = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.title3)
                                    .frame(width: 36, height: 32)
                                    .background(symbol == symbolName ? Color.accentColor.opacity(0.25) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6)
                                        .stroke(symbol == symbolName ? Color.accentColor : .clear, lineWidth: 1.5))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(symbol)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    Text("모음은 iCloud 동기화를 켜면 다른 Mac에도 나타납니다. 서버 하나를 여러 모음에 넣을 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editing == nil ? "만들기" : "저장") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 440, height: 420)
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            if let editing {
                name = editing.name
                symbolName = editing.symbolName
            }
        }
    }

    private func save() {
        if let editing {
            guard state.updateCollection(id: editing.id, name: name, symbolName: symbolName) else { return }
        } else {
            guard let created = state.createCollection(name: name, symbolName: symbolName) else { return }
            if !addingProfileIDs.isEmpty {
                state.setMembership(profileIDs: addingProfileIDs, collectionID: created.id, isMember: true)
            }
        }
        dismiss()
    }
}

/// 서버 우클릭 메뉴의 "모음" 하위 메뉴. 여러 서버를 고르면 모두에 적용한다.
struct CollectionMembershipMenu: View {
    @Environment(AppState.self) private var state
    let profileIDs: [String]
    let onCreateNew: () -> Void

    var body: some View {
        Menu("모음") {
            ForEach(state.collections) { collection in
                Toggle(isOn: membership(for: collection.id)) {
                    Label(collection.name, systemImage: collection.symbolName)
                }
            }
            if !state.collections.isEmpty { Divider() }
            Button("새 모음…", action: onCreateNew)
        }
    }

    /// 고른 서버가 모두 들어 있으면 켜짐. 누르면 모두 넣거나(일부만 들어 있을 때 포함) 모두 뺀다.
    private func membership(for collectionID: String) -> Binding<Bool> {
        Binding(
            get: {
                let members = state.profiles.filter { profileIDs.contains($0.id) }
                return !members.isEmpty && members.allSatisfy { $0.collectionIDs.contains(collectionID) }
            },
            set: { isMember in
                state.setMembership(profileIDs: profileIDs, collectionID: collectionID, isMember: isMember)
            }
        )
    }
}
