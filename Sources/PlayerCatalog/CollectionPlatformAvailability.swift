public nonisolated enum CollectionPlatformAvailability {
    public enum Platform: CaseIterable, Sendable {
        case iOS
        case macOS
        case visionOS
        case tvOS

        public static var current: Self {
#if os(iOS)
            .iOS
#elseif os(visionOS)
            .visionOS
#elseif os(tvOS)
            .tvOS
#else
            .macOS
#endif
        }
    }

    public static func isAvailable(
        iosOnly: Bool?,
        generativeOnly: Bool?,
        usesArtBlocksRenderer: Bool = false,
        on platform: Platform = .current
    ) -> Bool {
        guard iosOnly == true, generativeOnly == true else { return true }
        return platform == .iOS || (platform == .macOS && usesArtBlocksRenderer)
    }

    public static func isRendererAvailable(
        collectionId: String,
        isNative: Bool,
        on platform: Platform = .current
    ) -> Bool {
        if isNative, platform == .visionOS || platform == .tvOS {
            return false
        }

        switch collectionId {
        case "0x99a9b7c1116f9ceeb1652de04d5969cce509b069472",
             "0xa7d8d9ef8d8ce8992df33d8b8cf4aebabd5bd270356",
             "0xa7d8d9ef8d8ce8992df33d8b8cf4aebabd5bd270250":
            return platform != .visionOS && platform != .tvOS
        case "0x0a1bbd57033f57e7b6743621b79fcb9eb2ce367650",
             "0x0a1bbd57033f57e7b6743621b79fcb9eb2ce367667":
            return platform != .visionOS
        default:
            return true
        }
    }
}
