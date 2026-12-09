import Foundation
import Observation

public struct RefreshFailure: Identifiable, Equatable, Sendable {
    /// 실패한 대상 (예: "acme-prod · ap-northeast-2")
    public let source: String
    public let message: String
    public let suggestion: String?
    /// 로그인하면 해결되는 실패라면 해당 AWS CLI 프로필
    public let loginProfile: String?

    public var id: String { "\(source)|\(message)" }

    init(source: String, error: any Error) {
        self.source = source
        let localized = error as? LocalizedError
        self.message = localized?.errorDescription ?? "알 수 없는 오류가 발생했습니다."
        self.suggestion = localized?.recoverySuggestion
        self.loginProfile = (error as? AWSDiscoveryError)?.loginProfile
    }
}

/// 새로고침 진행 상황 (계정 × 리전 조회 수)
public struct RefreshProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
}

public enum RefreshStatus: Equatable, Sendable {
    case idle
    case refreshing
    case succeeded(Date)
    /// 일부 또는 전체 조회 실패. 성공한 대상의 결과는 반영되고 나머지는 캐시를 유지한다.
    case failed([RefreshFailure])
}

/// UI가 관찰하는 앱 상태. 서비스는 프로토콜로 주입받는다.
@MainActor
@Observable
public final class AppState {
    public private(set) var profiles: [ServerProfile]
    public private(set) var instances: [String: EC2Instance]
    public private(set) var localSettings: [String: LocalConnectionSettings]
    public var preferences: AppPreferences {
        didSet {
            guard preferences != oldValue else { return }
            persist(preferences, to: .preferences)
        }
    }
    public private(set) var availableAWSProfiles: [String] = []
    public private(set) var refreshStatus: RefreshStatus = .idle
    /// 이 Mac에서 AWS CLI를 찾지 못했는지 (시작 체크리스트에 표시)
    public private(set) var isAWSCLIMissing = false
    /// 계정 확인이 끝나 리전 조회를 시작하면 채워진다.
    public private(set) var refreshProgress: RefreshProgress?
    public private(set) var syncStatus: SyncStatus = .disabled
    public private(set) var syncAvailability: SyncAvailability?
    public private(set) var syncConflicts: [SyncConflict] = []
    /// iCloud 파일을 해석할 수 없어 동기화가 멈췄다 (사용자가 백업 후 다시 만들기를 고를 수 있다)
    public private(set) var syncFileUnreadable = false
    /// 사용자가 삭제한 서버 (복원할 수 있다)
    public private(set) var deletedProfiles: [ProfileTombstone] = []
    /// 서버 모음 (iCloud로 동기화)
    public private(set) var collections: [ServerCollection] = []
    public private(set) var deletedCollections: [CollectionTombstone] = []
    /// 마지막으로 iCloud와 맞춘 프로필 (3-way 병합 기준)
    private var syncBase: [ServerProfile] = []
    private var syncVersionResolutions: [ServerProfile] = []
    private var syncConflictDocument: SyncedProfilesDocument?
    private var isSyncing = false
    /// 로컬 파일 저장/읽기 실패 메시지
    public var persistenceError: String? {
        let messages = LocalStoreFile.allCases.compactMap { persistenceErrors[$0] }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    private var persistenceErrors: [LocalStoreFile: String] = [:]

    /// 조회로 확인한 계정 ID → AWS CLI 프로필
    private var accountProfiles: [String: String] = [:]
    /// 계정 ID → 사용자가 지정한 표시 이름 (이 Mac 전용)
    private var accountNames: [String: String] = [:]

    private let aws: any AWSDiscoveryService
    private let connectionService: any ConnectionService
    private let syncService: any SyncService
    private let sftpClientFactory: @Sendable (ConnectionTarget) -> any SFTPClient
    private let store: (any LocalStore)?
    private let now: @Sendable () -> Date

    public init(
        profiles: [ServerProfile],
        cachedInstances: [EC2Instance],
        localSettings: [LocalConnectionSettings] = [],
        preferences: AppPreferences,
        aws: any AWSDiscoveryService,
        connectionService: any ConnectionService,
        syncService: any SyncService,
        sftpClientFactory: @escaping @Sendable (ConnectionTarget) -> any SFTPClient = { OpenSSHSFTPClient(target: $0) },
        store: (any LocalStore)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.profiles = profiles
        self.instances = Dictionary(cachedInstances.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        self.localSettings = Dictionary(localSettings.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        self.preferences = preferences
        self.aws = aws
        self.connectionService = connectionService
        self.syncService = syncService
        self.sftpClientFactory = sftpClientFactory
        self.store = store
        self.now = now
    }

    /// 실제 AWS CLI로 조회하고, 실제 터미널에서 SSH로 접속하며, iCloud Drive로 동기화하는 상태.
    public static func live(
        store: any LocalStore,
        aws: any AWSDiscoveryService = AWSCLIDiscoveryService(),
        connectionService: any ConnectionService = TerminalConnectionService(),
        syncService: any SyncService = ICloudDriveSyncService()
    ) -> AppState {
        var loadErrors: [LocalStoreFile: String] = [:]
        func load<T: Decodable>(_ type: T.Type, _ file: LocalStoreFile) -> T? {
            do {
                return try store.load(type, from: file)
            } catch {
                loadErrors[file] = "\(file.rawValue) 읽기에 실패해 기본값으로 시작했습니다."
                return nil
            }
        }

        let state = AppState(
            profiles: load([ServerProfile].self, .profiles) ?? [],
            cachedInstances: load([EC2Instance].self, .instanceCache) ?? [],
            localSettings: load([LocalConnectionSettings].self, .localSettings) ?? [],
            preferences: load(AppPreferences.self, .preferences) ?? AppPreferences(),
            aws: aws,
            connectionService: connectionService,
            syncService: syncService,
            store: store
        )
        state.syncBase = load([ServerProfile].self, .syncBase) ?? []
        state.syncVersionResolutions = load([ServerProfile].self, .syncVersionResolutions) ?? []
        state.accountProfiles = load([String: String].self, .accountProfiles) ?? [:]
        state.accountNames = load([String: String].self, .accountNames) ?? [:]
        state.deletedProfiles = load([ProfileTombstone].self, .deletedProfiles) ?? []
        state.collections = load([ServerCollection].self, .collections) ?? []
        state.deletedCollections = load([CollectionTombstone].self, .deletedCollections) ?? []
        state.persistenceErrors = loadErrors
        return state
    }

    /// 샘플 데이터와 Mock 서비스로 구성한 상태 (Phase 1 기본값)
    public static func sample() -> AppState {
        let state = AppState(
            profiles: SampleData.profiles(includeManual: true),
            cachedInstances: SampleData.cachedInstances(),
            preferences: SampleData.preferences,
            aws: MockAWSDiscoveryService(
                accounts: SampleData.awsProfiles,
                instances: SampleData.liveInstances(),
                latency: .milliseconds(600)
            ),
            connectionService: MockConnectionService(),
            syncService: MockSyncService(),
            sftpClientFactory: { _ in MockSFTPClient(latency: .milliseconds(300)) }
        )
        // 서버 모음 예시: 운영 서버 두 대를 한 업체로 묶는다.
        if let collection = state.createCollection(name: "A업체", symbolName: "building.2") {
            let members = state.profiles.filter(\.isProduction).prefix(2).map(\.id)
            state.setMembership(profileIDs: Array(members), collectionID: collection.id, isMember: true)
        }
        return state
    }

    // MARK: - 조회

    public var isRefreshing: Bool { refreshStatus == .refreshing }

    /// 새로고침 때 동시에 실행하는 리전 조회 수
    static let maxConcurrentRegionFetches = 4

    /// 캐시에 있는 데이터 중 가장 최근 조회 시각
    public var lastFetchedAt: Date? { instances.values.map(\.lastFetchedAt).max() }

    public func items(
        filter: ServerFilter,
        query: String,
        scope: SearchScope = .all,
        state: InstanceStateFilter = .all
    ) -> [ServerListItem] {
        ServerSearch.filter(profiles.map { ServerListItem(profile: $0, instance: instances[$0.id]) },
                            by: filter, query: query, scope: scope, state: state)
    }

    public func item(id: String) -> ServerListItem? {
        profile(id: id).map { ServerListItem(profile: $0, instance: instances[$0.id]) }
    }

    public func profile(id: String) -> ServerProfile? {
        profiles.first { $0.id == id }
    }

    /// 화면에 보여줄 계정 이름: 사용자가 지정한 이름 > 이 Mac에서 그 계정을 조회하는 AWS CLI 프로필 이름
    /// > 서버 프로필에 저장된 별칭(처음 발견할 때의 프로필 이름, iCloud 동기화 값) > 계정 ID.
    /// 저장된 별칭은 바꾸지 않는다 — Mac마다 프로필 이름이 달라 동기화 충돌이 생길 수 있다.
    public func accountLabel(for accountID: String) -> String {
        if let name = accountNames[accountID], !name.isEmpty { return name }
        if let awsProfile = accountProfiles[accountID] { return awsProfile }
        return profiles.first { $0.accountID == accountID }?.accountAlias ?? accountID
    }

    /// 사용자가 지정한 계정 표시 이름. 없으면 nil.
    public func customAccountName(for accountID: String) -> String? { accountNames[accountID] }

    /// 사이드바에 보이는 계정 이름을 바꾼다 (이 Mac에만 저장). 빈 문자열이면 지워서 기본 이름으로 되돌린다.
    public func renameAccount(_ accountID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            accountNames.removeValue(forKey: accountID)
        } else {
            accountNames[accountID] = trimmed
        }
        persist(accountNames, to: .accountNames)
    }

    /// 사이드바 "AWS Accounts": 서버가 있는 계정 + 서버가 아직 없는 조회 대상 프로필.
    public var accounts: [AccountSummary] {
        let scanned = Set(preferences.profilesToScan)
        var result = Dictionary(grouping: profiles.filter { !$0.isManual }, by: \.accountID).map { accountID, servers in
            let awsProfile = accountProfiles[accountID]
            return AccountSummary(accountID: accountID, alias: accountLabel(for: accountID), serverCount: servers.count,
                                  awsProfile: awsProfile, isScanned: awsProfile.map(scanned.contains) ?? false)
        }
        let shownProfiles = Set(result.compactMap(\.awsProfile) + result.map(\.alias))
        for awsProfile in preferences.profilesToScan
        where availableAWSProfiles.contains(awsProfile) && !shownProfiles.contains(awsProfile) {
            if let accountID = accountProfiles.first(where: { $0.value == awsProfile })?.key {
                // 조회는 했지만 조회 리전에 서버가 없는 계정
                result.append(AccountSummary(accountID: accountID, alias: accountLabel(for: accountID), serverCount: 0, awsProfile: awsProfile))
            } else {
                result.append(AccountSummary(accountID: "profile:\(awsProfile)", alias: awsProfile, serverCount: 0,
                                             awsProfile: awsProfile, isPending: true))
            }
        }
        return result.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    public var accountSummaries: [AccountSummary] { accounts }

    /// Bastion 후보:
    /// - AWS 대상: 같은 계정의 다른 AWS 서버(공인 IP 필요) 또는 임의의 직접 추가 서버
    /// - 수동 추가 대상: 임의의 직접 추가 서버
    /// - 두 서버의 VPC를 알면 같은 VPC로 좁힌다. 현재 지정된 Bastion은 조건과 관계없이 남긴다.
    public func bastionCandidates(for profile: ServerProfile) -> [ServerProfile] {
        let targetVPC = instances[profile.id]?.vpcID
        return profiles.filter { candidate in
            guard candidate.id != profile.id else { return false }
            if candidate.id == profile.bastionProfileID { return true }
            if profile.isManual {
                return candidate.isManual
            }
            if candidate.isManual {
                return true
            }
            guard candidate.accountID == profile.accountID else { return false }
            guard let instance = instances[candidate.id], instance.publicIPAddress != nil else { return false }
            if let targetVPC, let candidateVPC = instance.vpcID { return targetVPC == candidateVPC }
            return true
        }
    }

    /// 설계서 7.1 조회 흐름: 프로필 → 계정 확인 → 리전 순회 → 인스턴스 병합.
    /// 선택한 프로필만 조회하며, 실패한 대상은 기존 캐시를 유지한다.
    public func refresh() async {
        guard !isRefreshing else { return }
        refreshStatus = .refreshing
        refreshProgress = nil
        defer { refreshProgress = nil }

        do {
            availableAWSProfiles = try await aws.listProfiles()
        } catch is CancellationError {
            refreshStatus = .idle
            return
        } catch {
            refreshStatus = .failed([RefreshFailure(source: "AWS CLI", error: error)])
            return
        }

        var failures: [RefreshFailure] = []
        var validProfiles: [(profile: String, accountID: String)] = []

        let awsService = aws
        // 계정 확인은 프로필마다 1~2초 걸리므로 동시에 실행한다 (프로필 수는 많지 않다). 결과는 프로필 순서대로 처리한다.
        let profilesToScan = preferences.profilesToScan
        let availableProfiles = availableAWSProfiles
        let identities: [Result<AWSCallerIdentity, any Error>] = await withTaskGroup(of: (Int, Result<AWSCallerIdentity, any Error>).self) { group in
            for (index, awsProfile) in profilesToScan.enumerated() {
                group.addTask {
                    guard availableProfiles.contains(awsProfile) else {
                        return (index, .failure(AWSDiscoveryError.profileNotFound(awsProfile)))
                    }
                    do {
                        return (index, .success(try await awsService.callerIdentity(profile: awsProfile)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var collected: [(Int, Result<AWSCallerIdentity, any Error>)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }

        for (awsProfile, result) in zip(profilesToScan, identities) {
            switch result {
            case .success(let identity):
                // 한 AWS CLI 프로필은 하나의 계정만 가리킨다. 자격 증명이 다른 계정으로 바뀌었으면
                // 예전 계정에 남은 매핑을 지워 두 계정이 같은 프로필 이름으로 표시되지 않게 한다.
                accountProfiles = accountProfiles.filter { $0.key == identity.accountID || $0.value != awsProfile }
                accountProfiles[identity.accountID] = awsProfile
                validProfiles.append((profile: awsProfile, accountID: identity.accountID))
            case .failure(is CancellationError):
                refreshStatus = .idle
                return
            case .failure(let error):
                failures.append(RefreshFailure(source: awsProfile, error: error))
            }
        }

        let regions = preferences.regions

        struct RegionFetchResult: Sendable {
            let order: Int
            let awsProfile: String
            let accountID: String
            let region: String
            let instances: [EC2Instance]?
            let error: (any Error)?
        }

        var tasks: [(order: Int, profile: String, accountID: String, region: String)] = []
        var orderIndex = 0
        for item in validProfiles {
            for region in regions {
                tasks.append((order: orderIndex, profile: item.profile, accountID: item.accountID, region: region))
                orderIndex += 1
            }
        }

        refreshProgress = RefreshProgress(completed: 0, total: tasks.count)
        let results: [RegionFetchResult] = await withTaskGroup(of: RegionFetchResult.self) { group in
            // 계정·리전이 많아도 AWS CLI 프로세스와 API 호출이 한꺼번에 몰리지 않게 동시 조회 수를 제한한다.
            var pending = tasks[...]
            func addNext() {
                guard let task = pending.popFirst() else { return }
                group.addTask {
                    do {
                        let found = try await awsService.describeInstances(profile: task.profile, region: task.region)
                        return RegionFetchResult(order: task.order, awsProfile: task.profile, accountID: task.accountID, region: task.region, instances: found, error: nil)
                    } catch {
                        return RegionFetchResult(order: task.order, awsProfile: task.profile, accountID: task.accountID, region: task.region, instances: nil, error: error)
                    }
                }
            }
            for _ in 0..<Self.maxConcurrentRegionFetches { addNext() }
            var collected: [RegionFetchResult] = []
            for await res in group {
                collected.append(res)
                refreshProgress = RefreshProgress(completed: collected.count, total: tasks.count)
                addNext()
            }
            return collected.sorted { $0.order < $1.order }
        }

        if Task.isCancelled {
            refreshStatus = .idle
            return
        }

        for result in results {
            if let error = result.error {
                if error is CancellationError {
                    refreshStatus = .idle
                    return
                }
                failures.append(RefreshFailure(source: "\(result.awsProfile) · \(result.region)", error: error))
            } else if let found = result.instances {
                merge(found, accountID: result.accountID, region: result.region, defaultAlias: result.awsProfile)
            }
        }

        persist(profiles, to: .profiles)
        persist(Array(instances.values), to: .instanceCache)
        persist(accountProfiles, to: .accountProfiles)
        refreshStatus = failures.isEmpty ? .succeeded(now()) : .failed(failures)
    }

    /// AWS CLI 로그인을 내장 터미널에서 실행할 세션.
    /// SSO 프로필이면 `aws sso login`, 그 외에는 `aws login`을 쓴다.
    public func loginSession(for awsProfile: String) async throws -> EmbeddedTerminalSession {
        let command = try await aws.loginCommand(profile: awsProfile)
        return EmbeddedTerminalSession(kind: .awsLogin(awsProfile: awsProfile), title: "AWS 로그인 · \(awsProfile)",
                                       destination: command.arguments.prefix(2).joined(separator: " "),
                                       isProduction: false, command: command)
    }

    /// 해당 프로필로 AWS 계정 확인(`sts get-caller-identity`)이 되는지. 로그인 완료 확인에 쓴다.
    public func isLoggedIn(awsProfile: String) async -> Bool {
        (try? await aws.callerIdentity(profile: awsProfile)) != nil
    }

    /// 새 AWS 계정(프로필)을 추가하는 대화형 세션. 성공하면 `completeAccountAddition`을 호출한다.
    public func addAccountSession(profile: String, method: AWSAccountSetupMethod) async throws -> EmbeddedTerminalSession {
        let command = try await aws.addAccountCommand(profile: profile, method: method)
        return EmbeddedTerminalSession(kind: .awsLogin(awsProfile: profile), title: "AWS 계정 추가 · \(profile)",
                                       destination: (["aws"] + method.arguments).joined(separator: " "),
                                       isProduction: false, command: command)
    }

    /// 계정 추가가 끝나면 조회 대상에 넣고 새로고침한다.
    /// 조회 대상이 비어 있으면 그동안 기본 프로필만 조회하던 것이므로 기본 프로필도 함께 유지한다.
    public func completeAccountAddition(profile: String) async {
        await reloadAWSProfiles()
        var enabled = preferences.enabledAWSProfiles
        if enabled.isEmpty, availableAWSProfiles.contains(preferences.defaultAWSProfile) {
            enabled.append(preferences.defaultAWSProfile)
        }
        if !enabled.contains(profile) { enabled.append(profile) }
        preferences.enabledAWSProfiles = enabled.sorted()
        await refresh()
    }

    /// 로컬 AWS CLI 설정의 프로필 이름만 읽는다 (네트워크·자격 증명 사용 없음).
    public func reloadAWSProfiles() async {
        do {
            availableAWSProfiles = try await aws.listProfiles()
            isAWSCLIMissing = false
        } catch AWSDiscoveryError.cliNotFound {
            isAWSCLIMissing = true
        } catch {
            // 다른 오류는 새로고침 때 원인과 함께 표시한다.
        }
    }

    /// 성공적으로 조회한 계정+리전의 캐시를 결과로 교체한다.
    /// 사라진 인스턴스는 캐시에서만 지우고, 사용자 프로필은 유지한다. 사용자가 삭제한 서버는 다시 추가하지 않는다.
    private func merge(_ found: [EC2Instance], accountID: String, region: String, defaultAlias: String) {
        let deletedIDs = Set(deletedProfiles.map(\.id))
        let found = found.filter { !deletedIDs.contains($0.id) }
        let foundIDs = Set(found.map(\.id))
        instances = instances.filter { id, instance in
            instance.accountID != accountID || instance.region != region || foundIDs.contains(id)
        }
        for instance in found {
            instances[instance.id] = instance
            if profile(id: instance.id) == nil {
                let alias = profiles.first { $0.accountID == instance.accountID }?.accountAlias ?? defaultAlias
                profiles.append(.discovered(from: instance, accountAlias: alias, now: now()))
            }
        }
    }

    // MARK: - 서버 모음

    /// 서버가 속한 모음 (삭제된 모음 ID는 건너뛴다)
    public func collections(of profile: ServerProfile) -> [ServerCollection] {
        collections.filter { profile.collectionIDs.contains($0.id) }
    }

    public func serverCount(in collectionID: String) -> Int {
        profiles.filter { $0.collectionIDs.contains(collectionID) }.count
    }

    /// 새 모음을 만든다. 이름이 비었거나 너무 길면 nil.
    @discardableResult
    public func createCollection(name: String, symbolName: String) -> ServerCollection? {
        guard let name = ServerCollection.validatedName(name) else { return nil }
        let symbol = ServerCollection.symbolChoices.contains(symbolName) ? symbolName : ServerCollection.defaultSymbol
        let collection = ServerCollection(name: name, symbolName: symbol, createdAt: now(), updatedAt: now())
        collections.append(collection)
        persist(collections, to: .collections)
        return collection
    }

    /// 이름·아이콘을 바꾼다. 이름이 비었거나 너무 길면 바꾸지 않고 false.
    @discardableResult
    public func updateCollection(id: String, name: String, symbolName: String) -> Bool {
        guard let index = collections.firstIndex(where: { $0.id == id }),
              let name = ServerCollection.validatedName(name) else { return false }
        let symbol = ServerCollection.symbolChoices.contains(symbolName) ? symbolName : collections[index].symbolName
        guard collections[index].name != name || collections[index].symbolName != symbol else { return true }
        collections[index].name = name
        collections[index].symbolName = symbol
        collections[index].updatedAt = now()
        persist(collections, to: .collections)
        return true
    }

    /// 모음을 지운다. 서버는 지우지 않는다.
    /// 서버 프로필에 남은 소속 ID는 건드리지 않는다: 여러 서버를 한꺼번에 수정하면
    /// 다른 Mac에서 같은 서버를 수정한 경우 동기화 충돌이 생기기 때문이다. 표시할 때 없는 모음은 건너뛴다.
    public func deleteCollection(id: String) {
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
        let removed = collections.remove(at: index)
        deletedCollections.removeAll { $0.id == id }
        // 시계가 어긋나도 삭제가 마지막 수정보다 나중으로 기록되게 한다.
        deletedCollections.append(CollectionTombstone(id: id, deletedAt: max(now(), removed.updatedAt)))
        persist(collections, to: .collections)
        persist(deletedCollections, to: .deletedCollections)
    }

    /// 서버들을 모음에 넣거나 뺀다. 이미 그 상태인 서버는 수정하지 않는다.
    public func setMembership(profileIDs: [String], collectionID: String, isMember: Bool) {
        guard collections.contains(where: { $0.id == collectionID }) else { return }
        var changed = false
        for index in profiles.indices where profileIDs.contains(profiles[index].id) {
            let contains = profiles[index].collectionIDs.contains(collectionID)
            guard contains != isMember else { continue }
            if isMember {
                profiles[index].collectionIDs = (profiles[index].collectionIDs + [collectionID]).sorted()
            } else {
                profiles[index].collectionIDs.removeAll { $0 == collectionID }
            }
            profiles[index].updatedAt = now()
            changed = true
        }
        if changed { persist(profiles, to: .profiles) }
    }

    // MARK: - 사용자 설정

    public func toggleFavorite(id: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].isFavorite.toggle()
        profiles[index].updatedAt = now()
        persist(profiles, to: .profiles)
    }

    /// 서버 프로필을 삭제하고 관련 캐시와 설정을 정리한다.
    /// 삭제 기록을 남겨 새로고침이나 다른 Mac과의 동기화로 되살아나지 않게 한다 (`restoreDeletedProfile`로 되돌린다).
    public func deleteProfile(id: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let removed = profiles.remove(at: index)
        deletedProfiles.removeAll { $0.id == id }
        // 시계가 어긋나도 삭제가 지운 값보다 나중으로 기록되게 한다.
        deletedProfiles.append(ProfileTombstone(profile: removed, deletedAt: max(now(), removed.updatedAt)))
        instances.removeValue(forKey: id)
        localSettings.removeValue(forKey: id)

        // 다른 프로필의 Bastion 참조가 이 프로필을 가리키고 있다면 해제한다.
        for idx in profiles.indices where profiles[idx].bastionProfileID == id {
            profiles[idx].bastionProfileID = nil
            profiles[idx].updatedAt = now()
        }

        persist(deletedProfiles, to: .deletedProfiles)
        persist(profiles, to: .profiles)
        persist(Array(instances.values), to: .instanceCache)
        persist(Array(localSettings.values), to: .localSettings)
    }

    /// 삭제한 서버를 목록에 되돌린다. 복원 시각이 삭제 시각보다 나중이므로 동기화에서도 복원이 우선한다.
    /// 캐시(IP·상태)는 지웠으므로 새로고침하면 다시 채워진다.
    public func restoreDeletedProfile(id: String) {
        guard let index = deletedProfiles.firstIndex(where: { $0.id == id }) else { return }
        let tombstone = deletedProfiles.remove(at: index)
        var restored = tombstone.profile
        // 저장 시각은 초 단위로 기록되므로 1초 여유를 두어 복원이 삭제보다 확실히 나중이 되게 한다.
        restored.updatedAt = max(now(), tombstone.deletedAt).addingTimeInterval(1)
        if profile(id: id) == nil { profiles.append(restored) }
        persist(deletedProfiles, to: .deletedProfiles)
        persist(profiles, to: .profiles)
    }

    public func localSettings(for id: String) -> LocalConnectionSettings {
        if let stored = localSettings[id] { return stored }
        let accountID = profile(id: id)?.accountID ?? ""
        return LocalConnectionSettings(
            profileID: id,
            awsCLIProfileName: accountProfiles[accountID] ?? preferences.defaultAWSProfile,
            terminalIdentifier: preferences.defaultTerminal
        )
    }

    /// 수동으로 추가하는 서버(AWS가 아닌 서버) 등록.
    /// 로컬 키 경로와 접속 설정을 저장하고 프로필 변경을 반영한다.
    @discardableResult
    public func addManualServer(profile: ServerProfile, settings: LocalConnectionSettings) -> [ValidationIssue] {
        var manualProfile = profile
        manualProfile.source = .manual
        var localSettingsValue = settings
        localSettingsValue.profileID = manualProfile.id

        let issues = InputValidator.validate(manualProfile) + InputValidator.validate(localSettingsValue, requiresAWSProfile: false)
        guard issues.isEmpty else { return issues }

        manualProfile.updatedAt = now()
        profiles.append(manualProfile)
        self.localSettings[manualProfile.id] = localSettingsValue
        persist(profiles, to: .profiles)
        persist(Array(self.localSettings.values), to: .localSettings)
        return []
    }

    /// 검증에 실패하면 변경하지 않고 문제 목록을 반환한다.
    /// 계정/리전/인스턴스 ID는 식별자이므로 변경할 수 없다. 수동 서버는 호스트를 변경할 수 있다.
    @discardableResult
    public func updateConnectionSettings(profile updated: ServerProfile, settings: LocalConnectionSettings) -> [ValidationIssue] {
        guard let index = profiles.firstIndex(where: { $0.id == updated.id }), settings.profileID == updated.id else {
            return [ValidationIssue(field: .instanceID, message: "서버 식별자는 변경할 수 없습니다.")]
        }
        let issues = InputValidator.validate(updated) + InputValidator.validate(settings, requiresAWSProfile: !updated.isManual)
        guard issues.isEmpty else { return issues }

        var profile = updated
        profile.updatedAt = now()
        profiles[index] = profile
        localSettings[settings.id] = settings
        persist(profiles, to: .profiles)
        persist(Array(localSettings.values), to: .localSettings)
        return []
    }

    // MARK: - iCloud 동기화

    public enum SyncResolution: Sendable {
        case keepLocal
        case keepRemote
    }

    public func refreshSyncAvailability() async {
        syncAvailability = await syncService.availability()
    }

    /// 마지막 동기화 시점을 기준으로 이 Mac과 iCloud의 프로필을 병합한다 (설계서 9.3).
    /// 양쪽에서 모두 바뀐 프로필은 덮어쓰지 않고 `syncConflicts`로 남긴다.
    /// 실패해도 이 Mac의 데이터는 그대로 두고 로컬 모드로 계속 동작한다.
    public func syncNow() async {
        guard preferences.iCloudSyncEnabled else {
            syncStatus = .disabled
            syncConflicts = []
            return
        }
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        syncStatus = .syncing

        syncFileUnreadable = false
        do {
            // 읽은 뒤 저장하기 전에 다른 Mac이 파일을 바꿨으면 다시 읽어 병합한다.
            var attempt = 1
            while true {
                do {
                    try await performSync()
                    break
                } catch SyncError.remoteChanged where attempt < 3 {
                    attempt += 1
                }
            }
        } catch is CancellationError {
            syncStatus = .disabled
        } catch {
            syncFileUnreadable = (error as? SyncError) == .invalidDocument
            syncStatus = .failed((error as? LocalizedError)?.errorDescription ?? "알 수 없는 오류")
        }
    }

    /// 해석할 수 없는 iCloud 파일을 백업해 두고, 이 Mac의 목록으로 새로 만든 뒤 다시 동기화한다.
    /// 다른 Mac의 변경 중 그 파일에만 있던 내용은 새 파일에 없으므로, 사용자가 직접 고를 때만 실행한다.
    /// - Returns: 백업한 파일 이름 (원래 파일이 없었으면 nil)
    @discardableResult
    public func rebuildSyncFile() async -> String? {
        guard preferences.iCloudSyncEnabled, !isSyncing else { return nil }
        isSyncing = true
        syncStatus = .syncing
        let document = SyncedProfilesDocument(profiles: profiles, deletedProfiles: deletedProfiles,
                                              collections: collections, deletedCollections: deletedCollections)
        let backup: String?
        do {
            backup = try await syncService.rebuild(with: document)
        } catch {
            isSyncing = false
            syncStatus = .failed((error as? LocalizedError)?.errorDescription ?? "알 수 없는 오류")
            return nil
        }
        // 새 파일 내용이 다음 병합의 기준이 된다.
        syncBase = profiles
        persist(syncBase, to: .syncBase)
        syncFileUnreadable = false
        isSyncing = false
        await syncNow()
        return backup
    }

    private func performSync() async throws {
        let snapshot = try await syncService.load()
        var conflicts: [String: SyncConflict] = [:]

        // 다른 Mac이 오프라인에서 남긴 파일 버전의 변경을 먼저 이 Mac 목록에 반영한다.
        // 기준(base)은 바꾸지 않아야 아래 병합에서 iCloud로 올라간다.
        var working = profiles
        var workingDeleted = deletedProfiles
        var workingCollections = collections
        var workingDeletedCollections = deletedCollections
        for version in snapshot.conflictVersions {
            let collectionResult = CollectionSyncMerger.merge(
                local: workingCollections, remote: version.collections,
                localDeleted: workingDeletedCollections, remoteDeleted: version.deletedCollections)
            workingCollections = collectionResult.collections
            workingDeletedCollections = collectionResult.deleted
            let resolvedProfiles = version.profiles.map { remote in
                if syncVersionResolutions.contains(where: { $0.hasSameContent(as: remote) }),
                   let local = working.first(where: { $0.id == remote.id }) {
                    return local
                }
                return remote
            }
            let result = ProfileSyncMerger.merge(local: working, remote: resolvedProfiles, base: syncBase,
                                                 localDeleted: workingDeleted, remoteDeleted: version.deletedProfiles,
                                                 remoteMayBeStale: true)
            working = result.local
            workingDeleted = result.deleted
            result.conflicts.forEach { conflicts[$0.id] = $0 }
        }

        let remoteProfiles = snapshot.document?.profiles ?? []
        let remoteDeleted = snapshot.document?.deletedProfiles ?? []
        let result = ProfileSyncMerger.merge(local: working, remote: remoteProfiles, base: syncBase,
                                             localDeleted: workingDeleted, remoteDeleted: remoteDeleted)
        result.conflicts.forEach { conflicts[$0.id] = $0 }
        let remoteCollections = snapshot.document?.collections ?? []
        let remoteDeletedCollections = snapshot.document?.deletedCollections ?? []
        let collectionResult = CollectionSyncMerger.merge(
            local: workingCollections, remote: remoteCollections,
            localDeleted: workingDeletedCollections, remoteDeleted: remoteDeletedCollections)

        // 충돌 파일은 모든 선택이 끝날 때까지 원본과 비교 기준을 그대로 보존한다.
        if !snapshot.conflictVersions.isEmpty && !conflicts.isEmpty {
            syncConflictDocument = snapshot.document
            syncConflicts = conflicts.values.sorted { $0.id < $1.id }
            syncStatus = .conflicts(syncConflicts.count)
            return
        }
        if result.local != profiles {
            profiles = result.local
        }
        if result.deleted != deletedProfiles {
            deletedProfiles = result.deleted
        }
        if collectionResult.collections != collections {
            collections = collectionResult.collections
        }
        if collectionResult.deleted != deletedCollections {
            deletedCollections = collectionResult.deleted
        }
        guard persist(profiles, to: .profiles), persist(deletedProfiles, to: .deletedProfiles),
              persist(collections, to: .collections), persist(deletedCollections, to: .deletedCollections) else {
            throw SyncError.fileAccess("로컬 프로필을 저장하지 못했습니다.")
        }
        if snapshot.document == nil || result.remote != remoteProfiles || result.deleted != remoteDeleted
            || collectionResult.collections != remoteCollections || collectionResult.deleted != remoteDeletedCollections
            || !snapshot.conflictVersions.isEmpty {
            try await syncService.save(SyncedProfilesDocument(profiles: result.remote, deletedProfiles: result.deleted,
                                                              collections: collectionResult.collections,
                                                              deletedCollections: collectionResult.deleted),
                                       replacing: snapshot.document,
                                       resolvingConflictVersions: snapshot.conflictVersions)
        }
        // iCloud에 저장이 끝난 뒤에만 기준을 옮긴다. 저장에 실패하면 다음 동기화에서 다시 올린다.
        syncBase = result.base
        persist(syncBase, to: .syncBase)
        syncVersionResolutions = []
        persist(syncVersionResolutions, to: .syncVersionResolutions)

        syncConflicts = conflicts.values.sorted {
            $0.local.displayName.localizedStandardCompare($1.local.displayName) == .orderedAscending
        }
        syncConflictDocument = snapshot.document
        syncStatus = syncConflicts.isEmpty ? .synced(now()) : .conflicts(syncConflicts.count)
    }

    /// 충돌 해결: 고른 쪽을 남기고 다시 동기화한다.
    public func resolveConflict(id: String, keep resolution: SyncResolution) async {
        guard !isSyncing, let conflict = syncConflicts.first(where: { $0.id == id }) else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let snapshot = try await syncService.load()
            let previousRemote = syncConflictDocument?.profiles.first { $0.id == id }
            let currentRemote = snapshot.document?.profiles.first { $0.id == id }
            if previousRemote != currentRemote {
                isSyncing = false
                await syncNow()
                return
            }
            if snapshot.conflictVersions.contains(where: { version in
                version.profiles.contains { $0.hasSameContent(as: conflict.remote) }
            }) {
                syncVersionResolutions.append(conflict.remote)
            }
            // 충돌 버전이 아닌 현재 주 문서를 기준으로 선택한 값을 올린다.
            syncBase.removeAll { $0.id == id }
            if let remote = snapshot.document?.profiles.first(where: { $0.id == id }) {
                syncBase.append(remote)
            }

            if resolution == .keepRemote, let index = profiles.firstIndex(where: { $0.id == id }) {
                profiles[index] = conflict.remote
            }
            guard persist(profiles, to: .profiles),
                  persist(syncBase, to: .syncBase),
                  persist(syncVersionResolutions, to: .syncVersionResolutions) else {
                throw SyncError.fileAccess("충돌 해결 결과를 로컬에 저장하지 못했습니다.")
            }
            syncConflicts.removeAll { $0.id == id }
        } catch {
            syncStatus = .failed((error as? LocalizedError)?.errorDescription ?? "알 수 없는 오류")
            return
        }
        isSyncing = false
        await syncNow()
    }

    // MARK: - 접속

    /// 마지막으로 조회해 둔 캐시 정보로 접속 대상을 만든다. AWS를 호출하지 않는다.
    /// (설계 변경: 설계서 7.4의 "접속 직전 재조회"를 사용자 결정으로 "캐시 우선 + 버튼으로 재조회"로 바꿨다.
    ///  IP가 바뀌었다면 HostKeyAlias 기반 호스트 키 검증이 엉뚱한 서버 접속을 막는다.)
    public func prepareConnection(for id: String) throws(ConnectionError) -> ConnectionTarget {
        guard let profile = profile(id: id) else { throw .instanceNotFound }
        let settings = localSettings(for: id)

        let issues = InputValidator.validate(profile) + InputValidator.validate(settings, requiresAWSProfile: !profile.isManual)
        guard issues.isEmpty else { throw .invalidConfiguration(issues.map(\.message)) }
        let cached = instances[id]
        if !profile.isManual && cached == nil { throw .noCachedInstance }

        var bastion: BastionInput?
        if profile.connectionType == .bastionSSH, let bastionID = profile.bastionProfileID,
           let bastionProfile = self.profile(id: bastionID) {
            bastion = BastionInput(profile: bastionProfile, instance: instances[bastionID],
                                   settings: localSettings(for: bastionID))
        }
        return try ConnectionPreflight.makeTarget(profile: profile, instance: cached, settings: settings, bastion: bastion)
    }

    /// Connect 버튼을 비활성화할 사유. 실제 접속 준비와 같은 검증을 쓴다.
    public func connectionBlockingReason(for id: String) -> ConnectionError? {
        do {
            _ = try prepareConnection(for: id)
            return nil
        } catch {
            return error
        }
    }

    /// 버튼으로 요청한 서버 한 대 재조회: 계정 확인 후 최신 상태와 IP로 캐시를 갱신한다.
    /// 인스턴스가 더 이상 없으면 캐시에서 지운다. 수동 서버는 조회할 대상이 없으므로 nil을 반환한다.
    @discardableResult
    public func refreshInstance(id: String) async throws(ConnectionError) -> EC2Instance? {
        guard let profile = profile(id: id) else { throw .instanceNotFound }
        if profile.isManual { return nil }
        let settings = localSettings(for: id)
        guard InputValidator.isValidAWSProfileName(settings.awsCLIProfileName) else {
            throw .invalidConfiguration(["AWS CLI 프로필 이름 형식이 올바르지 않습니다."])
        }

        let fresh: EC2Instance?
        do {
            let identity = try await aws.callerIdentity(profile: settings.awsCLIProfileName)
            guard identity.accountID == profile.accountID else {
                throw ConnectionError.accountMismatch(expected: profile.accountID, actual: identity.accountID)
            }
            fresh = try await aws.describeInstance(
                profile: settings.awsCLIProfileName, region: profile.region, instanceID: profile.instanceID)
        } catch let error as ConnectionError {
            throw error
        } catch let error as AWSDiscoveryError {
            throw .discoveryFailed(error)
        } catch {
            throw .discoveryFailed(.invalidResponse)
        }

        instances[id] = fresh
        persist(Array(instances.values), to: .instanceCache)
        return fresh
    }

    public func requiresProductionConfirmation(for profile: ServerProfile) -> Bool {
        preferences.confirmProductionConnections && profile.isProduction
    }

    /// Production 확인 정책은 UI가 아닌 이 계층에서 강제한다 (우회 방지).
    /// `terminal`을 지정하지 않으면 서버별 로컬 설정의 터미널을 사용한다.
    @discardableResult
    public func connect(_ target: ConnectionTarget, productionConfirmed: Bool, terminal: TerminalApp? = nil) async throws -> ConnectionOutcome {
        if requiresProductionConfirmation(for: target.profile) && !productionConfirmed {
            throw ConnectionError.productionConfirmationRequired
        }
        let app = terminal ?? TerminalApp(rawValue: target.settings.terminalIdentifier) ?? .iTerm2
        return try await connectionService.connect(target, in: app, preferNewTab: preferences.iTermOpensNewTab)
    }

    /// 서버 파일(SFTP) 접근. 접속과 같은 대상·검증을 쓰고, Production 확인도 접속과 똑같이 이 계층에서 강제한다.
    public func fileClient(for target: ConnectionTarget, productionConfirmed: Bool) throws(ConnectionError) -> any SFTPClient {
        if requiresProductionConfirmation(for: target.profile) && !productionConfirmed {
            throw .productionConfirmationRequired
        }
        if target.profile.connectionType == .ssm { throw .unsupportedConnectionType(.ssm) }
        return sftpClientFactory(target)
    }

    /// 터미널 실행이 실패했을 때 직접 붙여 넣을 수 있는 명령 (FR-015).
    public func commandLine(for target: ConnectionTarget) throws -> String {
        try SSHCommandBuilder().command(for: target).shellCommandLine
    }

    @discardableResult
    private func persist<T: Encodable>(_ value: T, to file: LocalStoreFile) -> Bool {
        guard let store else { return true }
        do {
            try store.save(value, to: file)
            persistenceErrors[file] = nil
            return true
        } catch {
            persistenceErrors[file] = "\(file.rawValue) 저장에 실패했습니다."
            return false
        }
    }
}
