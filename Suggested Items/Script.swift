// ∅ 2026 lil org

import os
import PlayerCatalog
import PlayerMedia

nonisolated struct Script: Sendable {
    typealias Metadata = CatalogScript
    typealias Kind = CatalogScript.Kind
    typealias RenderingProfile = CatalogScript.RenderingProfile
    typealias ExternalAssetDependency = CatalogScript.ExternalAssetDependency

    let id: String
    let address: String
    let name: String
    let abId: String
    let chain: Chain?
    let chainId: Int?
    let value: String
    let metadata: Metadata
    private let verifiedDigest: String?
    private let plan: OSAllocatedUnfairLock<RawHtmlGenerator.RenderPlan?>

    final class CatalogSource: Sendable {
        let item: SuggestedItem
        let dependency: PersistentArtworkDependency?
        fileprivate let metadata: Metadata
        fileprivate let plan = OSAllocatedUnfairLock(initialState: RawHtmlGenerator.RenderPlan?.none)

        fileprivate init(item: SuggestedItem, metadata: Metadata) {
            self.item = item
            self.metadata = metadata
            dependency = item.scriptDependency
        }

        func load(cache: PersistentArtworkDependencyCache, allowsDownloads: Bool) async throws -> Script {
            try Task.checkCancellation()
            let value: String
            if let dependency {
                value = try await cache.javaScript(for: dependency, allowsDownloads: allowsDownloads)
            } else if metadata.kind.isNativeRenderer {
                value = ""
            } else {
                throw PersistentArtworkDependencyCache.Failure.invalidDescriptor
            }
            try Task.checkCancellation()
            return Script(source: self, value: value)
        }
    }

    private static let catalogSources = OSAllocatedUnfairLock(initialState: [String: CatalogSource]())

    static func catalogSource(for collectionId: String) -> CatalogSource? {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId),
              let metadata = item.script else { return nil }
        return catalogSources.withLock { sources in
            if let source = sources[item.resourceName], source.metadata.sha256 == metadata.sha256 { return source }
            let source = CatalogSource(item: item, metadata: metadata)
            sources[item.resourceName] = source
            return source
        }
    }

    var renderPlan: RawHtmlGenerator.RenderPlan {
        plan.withLock { cached in
            if let cached { return cached }
            let result = RawHtmlGenerator.RenderPlan(script: self, verifiedDigest: verifiedDigest)
            cached = result
            return result
        }
    }

    var kind: Kind { metadata.kind }
    var nftPlayerDisplayTuning: String? { metadata.nftPlayerDisplayTuning }
    var renderingProfile: RenderingProfile? { metadata.renderingProfile }
    var requiresInitialCanvas: Bool? { metadata.requiresInitialCanvas }
    var additionalLibraries: [Kind]? { metadata.additionalLibraries }
    var isModule: Bool? { metadata.isModule }
    var externalAssetDependencies: [ExternalAssetDependency]? { metadata.externalAssetDependencies }
    var usesArtBlocksRenderer: Bool { metadata.usesArtBlocksRenderer }

    init(
        id: String,
        address: String,
        name: String,
        abId: String = "",
        chain: Chain? = nil,
        chainId: Int? = nil,
        value: String,
        metadata: Metadata
    ) {
        self.id = id
        self.address = address
        self.name = name
        self.abId = abId
        self.chain = chain
        self.chainId = chainId
        self.value = value
        self.metadata = metadata
        verifiedDigest = nil
        plan = OSAllocatedUnfairLock(initialState: nil)
    }

    init?(item: SuggestedItem, value: String) {
        guard let metadata = item.script else { return nil }
        self.init(
            id: item.id, address: item.address, name: item.name, abId: item.scriptProjectId,
            chain: item.chain, chainId: item.chainId, value: value, metadata: metadata
        )
    }

    private init(source: CatalogSource, value: String) {
        let item = source.item
        id = item.id
        address = item.address
        name = item.name
        abId = item.scriptProjectId
        chain = item.chain
        chainId = item.chainId
        self.value = value
        metadata = source.metadata
        verifiedDigest = source.dependency?.sha256
        plan = source.plan
    }
}
