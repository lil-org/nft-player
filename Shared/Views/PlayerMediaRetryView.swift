#if os(tvOS) || os(visionOS)
import SwiftUI

struct PlayerMediaRetryView: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(Strings.artworkUnavailable)
                .font(.headline)
            Button(Strings.retry, action: retry)
                .accessibilityIdentifier("artwork.retry")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}
#endif
