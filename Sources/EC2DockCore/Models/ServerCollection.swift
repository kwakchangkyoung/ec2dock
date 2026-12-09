import Foundation

/// 사용자가 만든 서버 모음 (예: "A업체"). 서버는 여러 모음에 속할 수 있다.
/// 소속은 서버 프로필(`ServerProfile.collectionIDs`)에 두고, 여기에는 이름과 아이콘만 둔다.
/// iCloud로 동기화한다.
public struct ServerCollection: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// SF Symbols 이름 (`ServerCollection.symbolChoices` 중 하나)
    public var symbolName: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString.lowercased(), name: String, symbolName: String,
                createdAt: Date, updatedAt: Date) {
        self.id = id
        self.name = name
        self.symbolName = symbolName
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static let maxNameLength = 40

    /// 모음 아이콘으로 고를 수 있는 기호
    public static let symbolChoices = [
        "folder", "building.2", "briefcase", "cart", "shippingbox", "house",
        "person.2", "globe", "cloud", "server.rack", "cpu", "bolt",
        "star", "flag", "tag", "bookmark", "heart", "leaf",
        "flame", "hammer", "wrench.and.screwdriver", "chart.bar", "film", "gamecontroller",
    ]

    public static let defaultSymbol = "folder"

    /// 앞뒤 공백을 지운 이름. 비었거나 너무 길면 nil.
    public static func validatedName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxNameLength else { return nil }
        return trimmed
    }
}

/// 삭제한 모음. 동기화로 다른 Mac에 삭제를 전파하고, 오래된 파일이 모음을 되살리지 않게 한다.
public struct CollectionTombstone: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var deletedAt: Date

    public init(id: String, deletedAt: Date) {
        self.id = id
        self.deletedAt = deletedAt
    }
}

/// 모음 정의 병합. 이름·아이콘뿐이라 충돌을 묻지 않고 나중에 수정한 쪽을 남긴다.
/// 한쪽 목록에 없다는 것만으로는 삭제로 보지 않고, 삭제는 삭제 기록으로만 전파한다.
/// 삭제한 뒤에 수정한 모음은 삭제 기록보다 우선한다.
public enum CollectionSyncMerger {
    public struct Result: Equatable, Sendable {
        public var collections: [ServerCollection]
        public var deleted: [CollectionTombstone]
    }

    public static func merge(local: [ServerCollection], remote: [ServerCollection],
                             localDeleted: [CollectionTombstone], remoteDeleted: [CollectionTombstone]) -> Result {
        var deletedByID = Dictionary((localDeleted + remoteDeleted).map { ($0.id, $0) },
                                     uniquingKeysWith: { $0.deletedAt >= $1.deletedAt ? $0 : $1 })
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var merged: [String: ServerCollection] = [:]
        for id in Set(localByID.keys).union(remoteByID.keys) {
            let candidates = [localByID[id], remoteByID[id]].compactMap { $0 }
            // 같은 시각이면 이 Mac 값을 쓴다 (내용이 같거나, 어느 쪽이든 다음 수정에서 맞춰진다).
            guard let latest = candidates.max(by: { $0.updatedAt < $1.updatedAt }) else { continue }
            if let tombstone = deletedByID[id], tombstone.deletedAt >= latest.updatedAt { continue }
            deletedByID.removeValue(forKey: id)
            merged[id] = latest
        }

        // 기존 순서를 유지하고, 새로 받은 모음은 만든 순서대로 뒤에 붙인다.
        var seen = Set<String>()
        var ordered: [ServerCollection] = []
        for collection in local + remote.sorted(by: { $0.createdAt < $1.createdAt })
        where seen.insert(collection.id).inserted {
            if let value = merged[collection.id] { ordered.append(value) }
        }
        return Result(collections: ordered, deleted: deletedByID.values.sorted { $0.id < $1.id })
    }
}
