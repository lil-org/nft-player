import SwiftUI
import PlayerSync

struct ContinueViewingPillsScrollView: View {
    let progresses: [PlayerViewingProgress]
    let availableWidth: CGFloat
    let resetID: Int
    let coverAssetName: (String) -> String
    let onSelect: (PlayerViewingProgress) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(progresses.prefix(10), id: \.collectionId) { progress in
                    button(for: progress)
                }
            }
            .padding(.horizontal, 16)
            .frame(
                minWidth: availableWidth,
                alignment: progresses.count == 1 ? .center : .leading
            )
        }
        .frame(width: availableWidth)
        .id(resetID)
    }

    private func button(for progress: PlayerViewingProgress) -> some View {
        Button {
            onSelect(progress)
        } label: {
            HStack(spacing: 10) {
                CollectionCoverThumbnail(assetName: coverAssetName(progress.collectionId))

                VStack(alignment: .leading, spacing: 2) {
                    Text(Strings.continueViewing)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(progress.collectionName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 250, alignment: .leading)
                        .layoutPriority(1)
                }

                Text(Strings.percent(progress.percent))
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                CapsuleButtonBackground(isInteractive: true)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
#if os(macOS)
        .focusable(false)
        .keyboardShortcut(progress.collectionId == progresses.first?.collectionId ? .defaultAction : nil)
#endif
        .accessibilityLabel(Text(verbatim: "\(Strings.continueViewing), \(progress.collectionName)"))
    }
}

struct CollectionCoverThumbnail: View {
    let assetName: String
    var size: CGFloat = 14
    var cornerRadius: CGFloat = 3

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        image
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay {
                shape.stroke(.white.opacity(0.22), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }

    private var image: some View {
        CollectionCoverImage(
            assetName: assetName,
            hasCover: SuggestedItemsService.item(resourceName: assetName)?.hasCover != false,
            placeholder: placeholder
        )
    }

    private var placeholder: Color {
#if os(macOS)
        .black
#else
        .white.opacity(0.18)
#endif
    }
}

struct CapsuleButtonBackground: View {
    var isInteractive = false

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.08))
            .glassEffect(.regular.tint(.black.opacity(0.42)).interactive(isInteractive), in: Capsule())
            .glassEffectTransition(.materialize)
    }
}
