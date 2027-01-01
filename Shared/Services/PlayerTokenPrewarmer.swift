// ∅ 2026 lil org

import Foundation
import PlayerSync

@MainActor
enum PlayerTokenPrewarmer {

    nonisolated struct PreparedToken: Sendable {
        private let collectionIdentity: UUID?
        private let token: GeneratedToken

        init?(source: CollectionCatalog.Source, tokenId: String?, savedIndex: Int? = nil) async {
            let resolution = await source.restorationResolution(tokenId: tokenId, tokenIndex: savedIndex)
            guard resolution.didResolveRequestedPosition,
                  let index = resolution.tokenIndex, let token = source.generateToken(at: index) else { return nil }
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
    private static var prewarmedTokens = [String: PreparedToken]()

    static func scheduleAfterLaunch(continueViewingProgress: PlayerViewingProgress?, initialCollectionIds: [String]) {
        guard !didScheduleLaunchPrewarm else { return }
        didScheduleLaunchPrewarm = true

        let resume = continueViewingProgress.flatMap { $0.isComplete ? nil : $0 }
        var candidates = [String]()
        for id in (resume.map { [$0.collectionId] } ?? []) + initialCollectionIds {
            guard !candidates.contains(id),
                  !CollectionCatalog.isDownloadableCollection(specificCollectionId: id) else { continue }
            candidates.append(id)
            if candidates.count == maximumLaunchTokenPrewarmCount { break }
        }

        guard !candidates.isEmpty else { return }
        Task(priority: .utility) {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            for id in candidates {
                guard !Task.isCancelled else { return }
                let progress = resume?.collectionId == id ? resume : nil
                if let token = await generateToken(collectionId: id, progress: progress) {
                    prewarmedTokens[id] = token
                }
            }
        }
    }

    static func preparedToken(for source: CollectionCatalog.Source, at index: Int) -> GeneratedToken? {
        guard let token = prewarmedTokens[source.id]?.token(for: source), token.tokenIndex == index else { return nil }
        return token
    }

    @concurrent
    private static func generateToken(collectionId: String, progress: PlayerViewingProgress?) async -> PreparedToken? {
        let prepared: PreparedCollection?
        do {
            prepared = try await CollectionCatalog.prepareCollection(collectionId: collectionId, allowsDownloads: false)
        } catch {
            return nil
        }
        let source = CollectionCatalog.Source(id: collectionId, preparedCollection: prepared)
        return await PreparedToken(source: source, tokenId: progress?.tokenId, savedIndex: progress?.tokenIndex)
    }
}
