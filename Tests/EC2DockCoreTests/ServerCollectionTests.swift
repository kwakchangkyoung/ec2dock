import Foundation
import Testing
@testable import EC2DockCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func collection(_ id: String, name: String = "A업체", symbol: String = "building.2", updated: Date = t0) -> ServerCollection {
    ServerCollection(id: id, name: name, symbolName: symbol, createdAt: t0, updatedAt: updated)
}

private func profile(_ instanceID: String = "i-0123456789abcdef0", collections: [String] = []) -> ServerProfile {
    var profile = ServerProfile(accountID: "111111111111", accountAlias: "acme", region: "ap-northeast-2",
                                instanceID: instanceID, displayName: "web", createdAt: t0, updatedAt: t0)
    profile.collectionIDs = collections
    return profile
}

@Suite("서버 모음 모델")
struct ServerCollectionModelTests {
    @Test func validatesName() {
        #expect(ServerCollection.validatedName("  A업체 ") == "A업체")
        #expect(ServerCollection.validatedName("   ") == nil)
        #expect(ServerCollection.validatedName(String(repeating: "가", count: 41)) == nil)
    }

    /// 이전 버전이 저장한 프로필(모음 키 없음)도 읽고, 모음이 없으면 키를 쓰지 않는다.
    @Test func profileWithoutCollectionsKeepsOldEncoding() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let plain = profile()
        let json = String(decoding: try encoder.encode(plain), as: UTF8.self)
        #expect(!json.contains("collectionIDs"))
        #expect(try decoder.decode(ServerProfile.self, from: Data(json.utf8)).collectionIDs == [])

        let tagged = profile(collections: ["c1", "c2"])
        let roundTrip = try decoder.decode(ServerProfile.self, from: encoder.encode(tagged))
        #expect(roundTrip.collectionIDs == ["c1", "c2"])
    }

    @Test func filterMatchesMembers() {
        #expect(ServerFilter.collection("c1").includes(profile(collections: ["c1"])))
        #expect(!ServerFilter.collection("c1").includes(profile(collections: ["c2"])))
    }
}

@Suite("동기화 문서 스키마 버전")
struct SyncDocumentSchemaTests {
    @Test func versionReflectsFeaturesInUse() {
        #expect(SyncedProfilesDocument(profiles: [profile()]).schemaVersion == 1)
        #expect(SyncedProfilesDocument(profiles: [.manual(displayName: "on-prem", host: "10.0.0.1", now: t0)]).schemaVersion == 2)
        #expect(SyncedProfilesDocument(profiles: [profile()], collections: [collection("c1")]).schemaVersion == 3)
        #expect(SyncedProfilesDocument(profiles: [profile(collections: ["c1"])]).schemaVersion == 3)
        #expect(SyncedProfilesDocument(profiles: [], deletedCollections: [CollectionTombstone(id: "c1", deletedAt: t0)]).schemaVersion == 3)
        #expect(ServerProfile.currentSchemaVersion == 3)
    }

    /// 모음이 없는 문서는 이전 버전과 같은 키만 쓴다 (이전 버전 앱과 계속 동기화).
    @Test func documentWithoutCollectionsOmitsKeys() throws {
        let data = try JSONEncoder().encode(SyncedProfilesDocument(profiles: [profile()]))
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("collections"))
        #expect(!json.contains("deletedCollections"))
    }

    @Test func roundTripsCollections() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = SyncedProfilesDocument(profiles: [profile(collections: ["c1"])], collections: [collection("c1")],
                                              deletedCollections: [CollectionTombstone(id: "c0", deletedAt: t0)])
        let decoded = try decoder.decode(SyncedProfilesDocument.self, from: encoder.encode(document))
        #expect(decoded == document)
    }

    /// 지금 앱이 쓴 모음 문서(스키마 3)를 이전 버전 기준(스키마 2까지만 읽음)이 거부하는지: 디코더의 버전 검사로 확인한다.
    @Test func newerSchemaIsRejectedByDecoder() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var document = SyncedProfilesDocument(profiles: [profile()], collections: [collection("c1")])
        document.schemaVersion = ServerProfile.currentSchemaVersion + 1
        #expect(throws: SyncError.self) { try ICloudDriveSyncService.decode(encoder.encode(document)) }
    }
}

@Suite("CollectionSyncMerger")
struct CollectionSyncMergerTests {
    @Test func unionOfBothSides() {
        let result = CollectionSyncMerger.merge(local: [collection("a")], remote: [collection("b")],
                                                localDeleted: [], remoteDeleted: [])
        #expect(result.collections.map(\.id) == ["a", "b"])
    }

    @Test func laterEditWins() {
        let local = collection("a", name: "A업체", updated: t0)
        let remote = collection("a", name: "A사", updated: t0.addingTimeInterval(60))
        let result = CollectionSyncMerger.merge(local: [local], remote: [remote], localDeleted: [], remoteDeleted: [])
        #expect(result.collections == [remote])
    }

    @Test func deletionPropagates() {
        let tombstone = CollectionTombstone(id: "a", deletedAt: t0.addingTimeInterval(10))
        let result = CollectionSyncMerger.merge(local: [], remote: [collection("a")],
                                                localDeleted: [tombstone], remoteDeleted: [])
        #expect(result.collections.isEmpty)
        #expect(result.deleted == [tombstone])
    }

    /// 삭제한 뒤 다른 Mac에서 고친 모음은 남는다.
    @Test func editAfterDeletionWins() {
        let tombstone = CollectionTombstone(id: "a", deletedAt: t0.addingTimeInterval(10))
        let renamed = collection("a", name: "새 이름", updated: t0.addingTimeInterval(20))
        let result = CollectionSyncMerger.merge(local: [], remote: [renamed], localDeleted: [tombstone], remoteDeleted: [])
        #expect(result.collections == [renamed])
        #expect(result.deleted.isEmpty)
    }

    /// 한쪽에 없다는 것만으로는 지우지 않는다.
    @Test func missingIsNotDeletion() {
        let result = CollectionSyncMerger.merge(local: [collection("a")], remote: [], localDeleted: [], remoteDeleted: [])
        #expect(result.collections.map(\.id) == ["a"])
    }
}

@Suite("서버 모음 AppState")
@MainActor
struct ServerCollectionStateTests {
    let aws = MockAWSDiscoveryService(accounts: SampleData.awsProfiles, instances: [])

    private func makeMac(sync: MockSyncService, profiles: [ServerProfile], store: InMemoryStore = InMemoryStore()) -> AppState {
        try? store.save(profiles, to: .profiles)
        var preferences = AppPreferences()
        preferences.iCloudSyncEnabled = true
        try? store.save(preferences, to: .preferences)
        return AppState.live(store: store, aws: aws, connectionService: MockConnectionService(), syncService: sync)
    }

    @Test func createTagAndFilter() {
        let mac = makeMac(sync: MockSyncService(), profiles: [profile("i-0aaaaaaaaaaaaaaa1"), profile("i-0bbbbbbbbbbbbbbb2")])
        let ids = mac.profiles.map(\.id)
        #expect(mac.createCollection(name: "  ", symbolName: "folder") == nil)
        guard let group = mac.createCollection(name: "A업체", symbolName: "building.2") else {
            Issue.record("모음을 만들지 못했습니다")
            return
        }
        mac.setMembership(profileIDs: ids, collectionID: group.id, isMember: true)
        #expect(mac.serverCount(in: group.id) == 2)
        #expect(mac.items(filter: .collection(group.id), query: "").count == 2)

        mac.setMembership(profileIDs: [ids[0]], collectionID: group.id, isMember: false)
        #expect(mac.serverCount(in: group.id) == 1)
        #expect(mac.collections(of: mac.profiles[1]) == [group])
    }

    @Test func unknownSymbolFallsBackAndRenameValidates() {
        let mac = makeMac(sync: MockSyncService(), profiles: [])
        let group = mac.createCollection(name: "B업체", symbolName: "not-a-symbol")
        #expect(group?.symbolName == ServerCollection.defaultSymbol)
        #expect(mac.updateCollection(id: group!.id, name: "", symbolName: "star") == false)
        #expect(mac.updateCollection(id: group!.id, name: "B사", symbolName: "star"))
        #expect(mac.collections.first?.name == "B사")
        #expect(mac.collections.first?.symbolName == "star")
    }

    /// 지운 모음은 목록과 필터에서 사라지고, 서버는 그대로 남는다.
    @Test func deleteKeepsServers() {
        let mac = makeMac(sync: MockSyncService(), profiles: [profile()])
        let group = mac.createCollection(name: "A업체", symbolName: "folder")!
        mac.setMembership(profileIDs: [profile().id], collectionID: group.id, isMember: true)
        mac.deleteCollection(id: group.id)
        #expect(mac.collections.isEmpty)
        #expect(mac.deletedCollections.map(\.id) == [group.id])
        #expect(mac.profiles.count == 1)
        #expect(mac.collections(of: mac.profiles[0]).isEmpty)
    }

    /// 집 Mac에서 만든 모음과 소속이 회사 Mac에 오고, 삭제도 전파된다.
    @Test func collectionsSyncBetweenMacs() async {
        let sync = MockSyncService()
        let home = makeMac(sync: sync, profiles: [profile()])
        await home.syncNow()
        let group = home.createCollection(name: "A업체", symbolName: "building.2")!
        home.setMembership(profileIDs: [profile().id], collectionID: group.id, isMember: true)
        await home.syncNow()
        #expect(await sync.document?.schemaVersion == 3)
        #expect(await sync.document?.collections == [group])

        let office = makeMac(sync: sync, profiles: [])
        await office.syncNow()
        #expect(office.collections == [group])
        #expect(office.items(filter: .collection(group.id), query: "").count == 1)

        office.deleteCollection(id: group.id)
        await office.syncNow()
        await home.syncNow()
        #expect(home.collections.isEmpty)
        #expect(home.deletedCollections.map(\.id) == [group.id])
    }

    /// 모음을 쓰지 않는 동안에는 이전 버전 앱이 읽을 수 있는 스키마를 유지한다.
    @Test func noCollectionsKeepsOldSchema() async {
        let sync = MockSyncService()
        let mac = makeMac(sync: sync, profiles: [profile()])
        await mac.syncNow()
        #expect(await sync.document?.schemaVersion == 1)
    }

    @Test func collectionsPersistLocally() {
        let store = InMemoryStore()
        let mac = makeMac(sync: MockSyncService(), profiles: [], store: store)
        let group = mac.createCollection(name: "A업체", symbolName: "folder")!
        let reloaded = AppState.live(store: store, aws: aws, connectionService: MockConnectionService(), syncService: MockSyncService())
        #expect(reloaded.collections == [group])
    }
}
