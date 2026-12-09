import Foundation

/// iCloud에 저장하는 문서. `ServerProfile`만 담으며
/// `LocalConnectionSettings`(키 경로, AWS CLI 프로필 매핑)와 IP 캐시는 구조적으로 포함할 수 없다.
public struct SyncedProfilesDocument: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var profiles: [ServerProfile]
    /// 삭제 기록. 목록에 없다는 것만으로는 삭제로 보지 않는다(읽기 실패·오래된 파일 버전과 구분할 수 없다).
    public var deletedProfiles: [ProfileTombstone]
    /// 서버 모음 정의와 삭제 기록 (스키마 3부터)
    public var collections: [ServerCollection]
    public var deletedCollections: [CollectionTombstone]

    /// `schemaVersion`을 지정하지 않으면 내용에 필요한 가장 낮은 버전을 쓴다.
    /// 이전 버전 앱은 자기가 모르는 버전의 파일을 읽지 않고 동기화를 멈추므로(덮어쓰지 않음),
    /// 새 기능을 쓰기 전까지는 낮은 버전을 유지해 이전 버전 앱과 계속 동기화되게 한다.
    /// 1: 기본, 2: 직접 추가한 서버, 3: 서버 모음
    public init(schemaVersion: Int? = nil, profiles: [ServerProfile],
                deletedProfiles: [ProfileTombstone] = [],
                collections: [ServerCollection] = [], deletedCollections: [CollectionTombstone] = []) {
        if let schemaVersion {
            self.schemaVersion = schemaVersion
        } else {
            let allProfiles = profiles + deletedProfiles.map(\.profile)
            let hasCollections = !collections.isEmpty || !deletedCollections.isEmpty
                || allProfiles.contains { !$0.collectionIDs.isEmpty }
            let hasManual = allProfiles.contains(where: \.isManual)
            self.schemaVersion = hasCollections ? 3 : hasManual ? 2 : 1
        }
        self.profiles = profiles
        self.deletedProfiles = deletedProfiles
        self.collections = collections
        self.deletedCollections = deletedCollections
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, profiles, deletedProfiles, collections, deletedCollections
    }

    /// 삭제 기록이나 모음이 없던 이전 버전의 파일도 읽는다.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        profiles = try container.decode([ServerProfile].self, forKey: .profiles)
        deletedProfiles = try container.decodeIfPresent([ProfileTombstone].self, forKey: .deletedProfiles) ?? []
        collections = try container.decodeIfPresent([ServerCollection].self, forKey: .collections) ?? []
        deletedCollections = try container.decodeIfPresent([CollectionTombstone].self, forKey: .deletedCollections) ?? []
    }

    /// 모음이 없으면 키를 쓰지 않아, 스키마 1·2 파일은 이전 버전과 똑같은 내용이 된다.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(deletedProfiles, forKey: .deletedProfiles)
        if !collections.isEmpty { try container.encode(collections, forKey: .collections) }
        if !deletedCollections.isEmpty { try container.encode(deletedCollections, forKey: .deletedCollections) }
    }
}

/// 사용자가 삭제한 서버 프로필. 새로고침이나 다른 Mac과의 동기화로 되살아나지 않게 하고, 복원할 수 있게 원래 값을 남긴다.
public struct ProfileTombstone: Codable, Identifiable, Equatable, Sendable {
    public var profile: ServerProfile
    public var deletedAt: Date

    public var id: String { profile.id }

    public init(profile: ServerProfile, deletedAt: Date) {
        self.profile = profile
        self.deletedAt = deletedAt
    }
}

/// iCloud에서 읽은 상태
public struct SyncSnapshot: Equatable, Sendable {
    /// 현재 파일 (아직 없으면 nil)
    public var document: SyncedProfilesDocument?
    /// 여러 Mac이 오프라인에서 동시에 저장해 iCloud가 남긴 다른 파일 버전들
    public var conflictVersions: [SyncedProfilesDocument]

    public init(document: SyncedProfilesDocument?, conflictVersions: [SyncedProfilesDocument] = []) {
        self.document = document
        self.conflictVersions = conflictVersions
    }
}

public enum SyncAvailability: Equatable, Sendable {
    /// location은 사용자에게 보여줄 저장 위치
    case available(location: String)
    case unavailable(reason: String)
}

public enum SyncError: Error, Equatable, Sendable {
    case unavailable(String)
    case downloading
    case newerSchema(Int)
    case invalidDocument
    case fileAccess(String)
    /// 읽은 뒤 저장하기 전에 다른 Mac이 파일을 바꿨다.
    case remoteChanged
}

extension SyncError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        case .downloading: "iCloud에서 파일을 내려받는 중입니다."
        case .newerSchema(let version): "더 새로운 버전의 EC2Dock이 저장한 데이터입니다 (스키마 \(version))."
        case .invalidDocument: "iCloud의 동기화 파일을 해석할 수 없습니다."
        case .fileAccess(let message): "iCloud 파일에 접근하지 못했습니다: \(message)"
        case .remoteChanged: "동기화하는 동안 다른 Mac이 iCloud 파일을 바꿨습니다."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unavailable: "시스템 설정 > Apple 계정 > iCloud에서 iCloud Drive를 켜세요. 그동안 이 Mac에서는 로컬 모드로 계속 동작합니다."
        case .downloading: "잠시 후 자동으로 다시 시도합니다."
        case .newerSchema: "이 Mac의 EC2Dock을 최신 버전으로 업데이트하세요. 데이터를 덮어쓰지 않았습니다."
        case .invalidDocument: "파일을 덮어쓰지 않았습니다. iCloud Drive의 EC2Dock 폴더를 확인하세요."
        case .fileAccess: "iCloud Drive 연결 상태를 확인한 뒤 다시 시도하세요."
        case .remoteChanged: "잠시 후 자동으로 다시 시도합니다."
        }
    }
}

public enum SyncStatus: Equatable, Sendable {
    case disabled
    case syncing
    case synced(Date)
    case conflicts(Int)
    case failed(String)

    public var summary: String {
        switch self {
        case .disabled: "사용 안 함 (로컬 모드)"
        case .syncing: "동기화 중…"
        case .synced(let date): "동기화됨 · \(date.formatted(date: .omitted, time: .shortened))"
        case .conflicts(let count): "충돌 \(count)건 · 해결이 필요합니다"
        case .failed(let message): "동기화 실패 · 로컬 모드로 계속 동작 (\(message))"
        }
    }
}

/// iCloud 동기화 저장소 계층
public protocol SyncService: Sendable {
    func availability() async -> SyncAvailability
    func load() async throws -> SyncSnapshot
    /// 지금 파일이 `expected`(마지막으로 읽은 문서, 없었으면 nil)와 같을 때만 저장한다. 다르면 `SyncError.remoteChanged`.
    /// 저장한 뒤 호출자가 병합을 완료한 충돌 버전만 해결 처리한다.
    func save(_ document: SyncedProfilesDocument, replacing expected: SyncedProfilesDocument?,
              resolvingConflictVersions: [SyncedProfilesDocument]) async throws
    /// 해석할 수 없는 파일을 백업해 두고 `document`로 새로 만든다. 백업 파일 이름을 돌려준다.
    func rebuild(with document: SyncedProfilesDocument) async throws -> String?
}

extension SyncService {
    public func save(_ document: SyncedProfilesDocument, replacing expected: SyncedProfilesDocument?) async throws {
        try await save(document, replacing: expected, resolvingConflictVersions: [])
    }
}
