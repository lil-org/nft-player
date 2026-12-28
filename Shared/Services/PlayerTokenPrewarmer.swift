// ∅ 2026 lil org

import Foundation
import PlayerSync

@MainActor
enum PlayerTokenPrewarmer {

    private struct TokenKey: Hashable, Sendable {
        let collectionId: String
        let tokenId: String?
    }

    nonisolated struct PreparedToken: Sendable {
        private let collectionIdentity: UUID?
        private let token: GeneratedToken

        init?(source: CollectionCatalog.Source, tokenId: String?) {
            let index: Int
            if let tokenId {
                guard let requestedIndex = source.tokenIndex(for: tokenId) else { return nil }
                index = requestedIndex
            } else {
                index = 0
            }
            guard let token = source.generateToken(at: index) else { return nil }
            self.token = token
            collectionIdentity = source.preparedCollection?.identity
        }

        func token(for source: CollectionCatalog.Source) -> GeneratedToken? {
            guard token.fullCollectionId == source.id,
                  collectionIdentity == source.preparedCollection?.identity else { return nil }
            return token
        }
    }

    private static let maximumLaunchTokenPrewarmCount = 2

    private static var didScheduleLaunchPrewarm = false
    private static var requestedKeys = Set<TokenKey>()
    private static var prewarmedTokens = [TokenKey: PreparedToken]()

    static func scheduleAfterLaunch(continueViewingProgress: PlayerViewingProgress?, initialCollectionIds: [String]) {
        guard !didScheduleLaunchPrewarm else { return }
        didScheduleLaunchPrewarm = true

        var candidates = [TokenKey]()
        let continueCollectionId: String?
        if let continueViewingProgress, !continueViewingProgress.isComplete {
            let tokenKey = TokenKey(collectionId: continueViewingProgress.collectionId, tokenId: continueViewingProgress.tokenId)
            if shouldPrewarm(tokenKey) {
                candidates.append(tokenKey)
            }
            continueCollectionId = continueViewingProgress.collectionId
        } else {
            continueCollectionId = nil
        }
        initialCollectionIds.forEach { collectionId in
            guard collectionId != continueCollectionId else { return }
            let tokenKey = TokenKey(collectionId: collectionId, tokenId: nil)
            guard shouldPrewarm(tokenKey) else { return }
            candidates.append(tokenKey)
        }

        let dedupedCandidates = candidates.reduce(into: [TokenKey]()) { result, candidate in
            guard !result.contains(candidate) else { return }
            result.append(candidate)
        }
        let launchCandidates = Array(
            dedupedCandidates.prefix(maximumLaunchTokenPrewarmCount)
        )
        Task(priority: .utility) {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            for candidate in launchCandidates {
                guard !Task.isCancelled else { return }
                await requestTokenPrewarm(candidate)
            }
        }
    }

    static func preparedToken(for source: CollectionCatalog.Source, initialTokenId: String?) -> GeneratedToken? {
        let key = TokenKey(collectionId: source.id, tokenId: initialTokenId)
        return prewarmedTokens[key]?.token(for: source)
    }

    private static func requestTokenPrewarm(_ key: TokenKey) async {
        guard shouldPrewarm(key) else { return }

        guard prewarmedTokens[key] == nil,
              requestedKeys.insert(key).inserted else {
            return
        }

        defer { requestedKeys.remove(key) }
        guard let token = await generateToken(for: key) else { return }
        prewarmedTokens[key] = token
    }

    @concurrent
    private static func generateToken(for key: TokenKey) async -> PreparedToken? {
        let prepared: PreparedCollection?
        do {
            prepared = try await CollectionCatalog.prepareCollection(collectionId: key.collectionId, allowsDownloads: false)
        } catch {
            return nil
        }
        let source = CollectionCatalog.Source(id: key.collectionId, preparedCollection: prepared)
        return PreparedToken(source: source, tokenId: key.tokenId)
    }

    private static func shouldPrewarm(_ key: TokenKey) -> Bool {
        !CollectionCatalog.isDownloadableCollection(specificCollectionId: key.collectionId)
    }
}
