// ∅ 2026 lil org

import UIKit
import PlayerMediaCache
import PlayerMedia

fileprivate weak var currentDisplay: ExternalDisplayViewController?
private weak var currentSession: MobilePlaybackSession?
fileprivate var currentToken = GeneratedToken.empty
fileprivate var currentAdjacentImage: DownloadableMediaDescriptor?

func updateExternalDisplayToken(
    _ token: GeneratedToken, media: PlayerMediaRequest? = nil, from session: MobilePlaybackSession? = nil
) {
    currentSession = session
    currentToken = token
    currentAdjacentImage = media?.descriptor == token.downloadableMediaDescriptor ? media?.adjacentImage : nil
    currentDisplay?.renderCurrentItem()
}

func replayExternalDisplayIfCurrent(_ token: GeneratedToken, from session: MobilePlaybackSession) {
    guard currentSession === session, currentToken == token else { return }
    currentDisplay?.renderCurrentItem(replay: true)
}

class ExternalDisplayViewController: UIViewController {
    
    private let artworkDependencyCache: PersistentArtworkDependencyCache
    private let mediaCache: DownloadableMediaCache
    private lazy var mediaRenderer = FullscreenTokenMediaRenderer(
        containerView: view,
        artworkDependencyCache: artworkDependencyCache
    )
    private lazy var pageMedia = PlayerPageMediaCoordinator(
        renderer: mediaRenderer,
        dependencies: .live(cache: mediaCache, fitsHTMLToViewport: true),
        surface: .externalDisplay,
        onWaitingForFile: { [weak self] in
            guard let self else { return }
            placeholderStack.isHidden = true
            view.bringSubviewToFront(loadingIndicator)
            loadingIndicator.startAnimating()
        },
        onMediaUnavailable: { [weak self] in
            guard let self else { return }
            loadingIndicator.stopAnimating()
            mediaRenderer.clearContent()
            placeholderLabel.text = Strings.artworkUnavailable
            placeholderStack.isHidden = false
            view.bringSubviewToFront(placeholderStack)
        },
        onContentMetrics: { [weak self] _, _ in
            self?.placeholderStack.isHidden = true
            self?.loadingIndicator.stopAnimating()
        },
        hasActiveZoomTransform: { false }
    )
    private var placeholderStack: UIStackView!
    private let placeholderLabel = UILabel()
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    private var renderedToken: GeneratedToken?
    private var willOrDidAppear = false
    private var laidOutArtworkSize: CGSize = .zero
    private var artworkResizeTask: Task<Void, Never>?

#if DEBUG
    var imageFallbackPreloadForTesting: URL? { mediaRenderer.imageFallbackPreload }
#endif
    
    init(
        artworkDependencyCache: PersistentArtworkDependencyCache = .shared,
        mediaCache: DownloadableMediaCache = .shared
    ) {
        self.artworkDependencyCache = artworkDependencyCache
        self.mediaCache = mediaCache
        super.init(nibName: nil, bundle: nil)
        currentDisplay = self
        renderCurrentItem()
    }
    
    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    isolated deinit {
        artworkResizeTask?.cancel()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .darkGray
        loadingIndicator.color = .white
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        willOrDidAppear = true
        renderCurrentItem()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        willOrDidAppear = false
        loadingIndicator.stopAnimating()
        artworkResizeTask?.cancel()
        if renderedToken?.downloadableMediaDescriptor != nil {
            pageMedia.clear()
            renderedToken = nil
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 0, size.height > 0, size != laidOutArtworkSize else { return }
        let hadLayout = laidOutArtworkSize != .zero
        laidOutArtworkSize = size
        artworkResizeTask?.cancel()
        artworkResizeTask = nil
        guard hadLayout, willOrDidAppear, view.window != nil else { return }
        let token = renderedToken
        artworkResizeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, self.renderedToken == token, self.viewIfLoaded?.window != nil else { return }
            self.artworkResizeTask = nil
            _ = self.mediaRenderer.reloadStableArtworkAfterResize()
        }
    }
    
    private func ensurePlaceholder() {
        guard placeholderStack == nil else { return }
        let imageView = UIImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 27
        imageView.image = Images.appIcon
        let label = placeholderLabel
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .largeTitle)
        label.textAlignment = .center
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        
        placeholderStack = UIStackView(arrangedSubviews: [imageView, label])
        placeholderStack.translatesAutoresizingMaskIntoConstraints = false
        placeholderStack.axis = .vertical
        placeholderStack.spacing = 34
        placeholderStack.alignment = .center
        placeholderStack.overrideUserInterfaceStyle = .dark
        view.addSubview(placeholderStack)
        
        NSLayoutConstraint.activate([
            placeholderStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            placeholderStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 192),
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20)
        ])
    }
    
    fileprivate func renderCurrentItem(replay: Bool = false) {
        if replay, renderedToken == currentToken {
            pageMedia.clear()
            renderedToken = nil
        }
        guard willOrDidAppear else { return }
        
        ensurePlaceholder()
        
        let sameToken = currentToken == renderedToken
        mediaRenderer.setImageFallbackPreload(
            currentAdjacentImage?.url,
            forCurrentPage: sameToken && currentToken.downloadableMediaDescriptor != nil && !pageMedia.isShowingLocalMedia
        )
        if sameToken {
            if currentToken.downloadableMediaDescriptor != nil {
                pageMedia.updateAdjacentImage(currentAdjacentImage)
            }
            return
        }

        artworkResizeTask?.cancel()
        artworkResizeTask = nil
        loadingIndicator.stopAnimating()
        placeholderLabel.text = Strings.selectSomethingInTheApp
        if renderedToken?.downloadableMediaDescriptor != nil, currentToken.downloadableMediaDescriptor == nil {
            pageMedia.clear()
        }
        renderedToken = currentToken
        switch currentToken.content {
        case let .nativeCard(kind):
            renderNativeMetalCard(currentToken, renderKind: kind)
        case let .downloadable(descriptor):
            placeholderStack.isHidden = !descriptor.isStaticImage
            if !descriptor.isStaticImage { mediaRenderer.prepareDownloadableWebView() }
            pageMedia.render(.downloadable(PlayerMediaRequest(descriptor, adjacent: currentAdjacentImage)))
        case let .web(source):
            renderWebContent(source)
        }
    }

    private func renderWebContent(_ source: ArtworkSource) {
        mediaRenderer.configureArtBlocksRendering(
            collectionId: currentToken.fullCollectionId,
            tokenId: currentToken.id
        )
        mediaRenderer.renderWebContent(
            source,
            hidesEmptyWebContent: true,
            onBegin: { [weak self] in
                self?.placeholderStack.isHidden = !source.isEmpty
            }
        )
    }

    private func renderNativeMetalCard(_ token: GeneratedToken, renderKind: NativeMetalCardRenderKind) {
        placeholderStack.isHidden = true
        mediaRenderer.renderNativeMetalCard(tokenId: token.id, renderKind: renderKind)
    }

}
