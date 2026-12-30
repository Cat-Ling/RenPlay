// SPDX-FileCopyrightText: 2026 RenPlay Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(UIKit) && canImport(SwiftUI)
import Photos
import RenPlayCore
import SwiftUI
import UIKit

struct AssetThumbView: View {
    private enum LoadState {
        case loading
        case loaded(CachedThumbnail)
        case failed
    }

    let item: AssetItem
    let aspectFit: Bool
    let showFilename: Bool
    var gameID: UUID? = nil
    var smbReader: SMBPooledReader? = nil
    var reloadToken: Int = 0
    let onDimensionsDecoded: (Int, Int) -> Void
    var onSMBError: ((String) -> Void)? = nil

    @State private var loadState: LoadState = .loading

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(1.0, contentMode: .fit)
            .overlay {
                switch loadState {
                case .loaded(let entry):
                    let shouldFit = aspectFit || entry.isExtremeAspectOrTiny || item.assetClass == .uiElement
                    if shouldFit {
                        Image(uiImage: entry.image)
                            .resizable()
                            .scaledToFit()
                            .padding(entry.isExtremeAspectOrTiny ? 6 : 2)
                    } else {
                        Image(uiImage: entry.image)
                            .resizable()
                            .scaledToFill()
                    }
                case .failed:
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                case .loading:
                    Color.clear
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showFilename {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.68)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 24)
                    .overlay(alignment: .bottomLeading) {
                        Text(item.displayName)
                            .font(.caption2)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.bottom, 3)
                    }
                }
            }
            .contentShape(.rect)
            .task(id: "\(item.id)#\(reloadToken)") {
                let key = ThumbnailCache.cacheKey(for: item, maxPixelSize: 260)
                if let cached = ThumbnailCache.shared.entry(forKey: key) {
                    loadState = .loaded(cached)
                    if cached.pixelWidth > 0 && cached.pixelHeight > 0 {
                        onDimensionsDecoded(cached.pixelWidth, cached.pixelHeight)
                    }
                    return
                }
                loadState = .loading
                let result = await GalleryThumbnailLoader.shared.loadThumbnail(
                    for: item,
                    gameID: gameID,
                    maxPixelSize: 260,
                    smbReader: smbReader
                )
                guard !Task.isCancelled else { return }
                if let loaded = result.thumbnail {
                    loadState = .loaded(loaded)
                    if loaded.pixelWidth > 0 && loaded.pixelHeight > 0 {
                        onDimensionsDecoded(loaded.pixelWidth, loaded.pixelHeight)
                    }
                } else {
                    loadState = .failed
                    if let err = result.smbError {
                        onSMBError?(err)
                    }
                }
            }
            .onDisappear {
                // Release decoded cell bitmap once scrolled off-screen so thousands of cells don't pin RAM.
                loadState = .loading
            }
    }
}

// MARK: - Apple Photos-Style Fullscreen Viewer

struct FullscreenGalleryViewer: View {
    let items: [AssetItem]
    var gameID: UUID? = nil
    var smbReader: SMBPooledReader? = nil

    @State private var currentIndex: Int
    @State private var showChrome = true
    @State private var showCheckerboard = false
    @State private var showInfoSheet = false
    @State private var decodedMeta: [String: DecodedImageMeta] = [:]
    @State private var dismissDragOffset: CGSize = .zero
    @State private var dismissProgress: CGFloat = 0
    @State private var isDismissing = false
    @State private var saveToastMessage: String?
    @State private var shareActivityURL: URL?

    @Environment(\.dismiss) private var dismiss

    init(items: [AssetItem], initialID: String, gameID: UUID? = nil, smbReader: SMBPooledReader? = nil) {
        self.items = items
        self.gameID = gameID
        self.smbReader = smbReader
        let idx = items.firstIndex(where: { $0.id == initialID }) ?? 0
        _currentIndex = State(initialValue: idx)
    }

    private var currentItem: AssetItem? {
        guard !items.isEmpty else { return nil }
        return items[min(max(0, currentIndex), items.count - 1)]
    }

    private var backdropOpacity: Double {
        max(0, 1.0 - Double(dismissProgress) * 1.15)
    }

    private var dragScale: CGFloat {
        max(0.84, 1.0 - dismissProgress * 0.16)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()

            if !items.isEmpty {
                PhotosPageViewController(
                    items: items,
                    currentIndex: $currentIndex,
                    showCheckerboard: showCheckerboard,
                    smbReader: smbReader,
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChrome.toggle()
                        }
                    },
                    onImageDecoded: { id, meta in
                        decodedMeta[id] = meta
                    },
                    onDismissDragChanged: { translation, progress in
                        guard !isDismissing else { return }
                        dismissDragOffset = translation
                        dismissProgress = progress
                    },
                    onDismissDragEnded: { shouldDismiss, direction in
                        if shouldDismiss {
                            guard !isDismissing else { return }
                            isDismissing = true
                            withAnimation(.easeOut(duration: 0.16)) {
                                dismissDragOffset = CGSize(width: dismissDragOffset.width, height: direction * 380)
                                dismissProgress = 1.0
                            }
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(160))
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    dismiss()
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                dismissDragOffset = .zero
                                dismissProgress = 0
                            }
                        }
                    }
                )
                .ignoresSafeArea()
                .scaleEffect(dragScale)
                .offset(dismissDragOffset)
            }

            if showChrome && dismissProgress < 0.05 {
                chromeOverlay
                    .transition(.opacity)
            }

            if let toast = saveToastMessage {
                VStack {
                    Spacer()
                    Label(toast, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: .capsule)
                        .environment(\.colorScheme, .dark)
                        .padding(.bottom, 130)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!showChrome)
        .sheet(isPresented: $showInfoSheet) {
            if let item = currentItem {
                AssetInfoSheet(item: item, meta: decodedMeta[item.id])
                    .presentationDetents([.medium])
            }
        }
        .sheet(
            isPresented: Binding(
                get: { shareActivityURL != nil },
                set: { if !$0 { shareActivityURL = nil } }
            )
        ) {
            if let url = shareActivityURL {
                ActivityShareSheet(activityItems: [url])
                    .ignoresSafeArea()
            }
        }
    }

    private var chromeOverlay: some View {
        VStack(spacing: 0) {
            // Top Photos-style bar
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Close viewer")

                VStack(spacing: 1) {
                    if let item = currentItem {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(currentIndex + 1) of \(items.count) • \(item.folderCategory)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)

                Button {
                    showCheckerboard.toggle()
                } label: {
                    Image(systemName: showCheckerboard ? "checkerboard.rectangle" : "square.dashed")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showCheckerboard ? Color.accentColor : .white)
                        .frame(width: 36, height: 36)
                        .contentShape(.circle)
                }
                .accessibilityLabel("Toggle transparency backdrop")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
            .environment(\.colorScheme, .dark)

            Spacer()

            // Bottom Photos-style filmstrip scrubber + action bar
            VStack(spacing: 0) {
                if items.count > 1 {
                    PhotoFilmstripScrubber(
                        items: items,
                        currentIndex: $currentIndex,
                        gameID: gameID,
                        smbReader: smbReader
                    )
                    .padding(.vertical, 8)
                }

                Divider()
                    .overlay(Color.white.opacity(0.15))

                HStack {
                    Button {
                        exportCurrentForShare()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Share image")

                    Spacer()

                    Button {
                        showInfoSheet = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Image info")

                    Spacer()

                    Button {
                        saveCurrentToPhotos()
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Save to Photos")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            .background(.ultraThinMaterial)
            .environment(\.colorScheme, .dark)
        }
    }

    private func exportCurrentForShare() {
        guard let item = currentItem else { return }
        let reader = smbReader
        Task.detached(priority: .userInitiated) {
            guard let data = item.loadData(smbReader: reader) else {
                await MainActor.run {
                    showToast("Unable to export image")
                }
                return
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("renplay-gallery-share", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(item.displayName)
                try data.write(to: url, options: .atomic)
                await MainActor.run {
                    shareActivityURL = url
                }
            } catch {
                await MainActor.run {
                    showToast("Unable to export image")
                }
            }
        }
    }

    private func saveCurrentToPhotos() {
        guard let item = currentItem else { return }
        let reader = smbReader
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                showToast("Photos access denied")
                return
            }
            let data = await Task.detached(priority: .userInitiated) {
                item.loadData(smbReader: reader)
            }.value
            guard let data else {
                showToast("Unable to load image")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, data: data, options: nil)
                }
                showToast("Saved to Photos")
            } catch {
                showToast("Could not save image")
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            saveToastMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.easeInOut(duration: 0.25)) {
                if saveToastMessage == message {
                    saveToastMessage = nil
                }
            }
        }
    }
}

// MARK: - Bottom Thumbnail Filmstrip Scrubber

private struct PhotoFilmstripScrubber: View {
    let items: [AssetItem]
    @Binding var currentIndex: Int
    var gameID: UUID? = nil
    var smbReader: SMBPooledReader? = nil

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 2) {
                    ForEach(items.indices, id: \.self) { idx in
                        let item = items[idx]
                        let isSelected = idx == currentIndex
                        FilmstripThumbCell(item: item, isSelected: isSelected, gameID: gameID, smbReader: smbReader)
                            .id(idx)
                            .padding(.horizontal, isSelected ? 6 : 0)
                            .onTapGesture {
                                currentIndex = idx
                            }
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 44)
            .onAppear {
                proxy.scrollTo(currentIndex, anchor: .center)
            }
            .onChange(of: currentIndex) { _, newIdx in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }
}

private struct FilmstripThumbCell: View {
    let item: AssetItem
    let isSelected: Bool
    var gameID: UUID? = nil
    var smbReader: SMBPooledReader? = nil

    @State private var thumb: UIImage?

    var body: some View {
        Color(.secondarySystemFill)
            .frame(width: isSelected ? 42 : 28, height: 42)
            .overlay {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .clipShape(.rect(cornerRadius: 4))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.white, lineWidth: 1.5)
                }
            }
            .animation(.easeOut(duration: 0.16), value: isSelected)
            .task(id: item.id) {
                let gridKey = ThumbnailCache.cacheKey(for: item, maxPixelSize: 260)
                if let cached = ThumbnailCache.shared.image(forKey: gridKey) {
                    thumb = cached
                    return
                }
                let result = await GalleryThumbnailLoader.shared.loadThumbnail(
                    for: item,
                    gameID: gameID,
                    maxPixelSize: 120,
                    smbReader: smbReader
                )
                guard !Task.isCancelled else { return }
                thumb = result.thumbnail?.image
            }
            .onDisappear {
                thumb = nil
            }
    }
}

// MARK: - Info Sheet & Share Sheet

private struct PhotosPageViewController: UIViewControllerRepresentable {
    let items: [AssetItem]
    @Binding var currentIndex: Int
    let showCheckerboard: Bool
    var smbReader: SMBPooledReader? = nil
    let onSingleTap: () -> Void
    let onImageDecoded: (String, DecodedImageMeta) -> Void
    let onDismissDragChanged: (CGSize, CGFloat) -> Void
    let onDismissDragEnded: (Bool, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        context.coordinator.pageViewController = pager

        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPan(_:))
        )
        dismissPan.delegate = context.coordinator
        dismissPan.maximumNumberOfTouches = 1
        pager.view.addGestureRecognizer(dismissPan)
        context.coordinator.dismissPan = dismissPan

        if let pagerScrollView = pager.view.subviews.compactMap({ $0 as? UIScrollView }).first {
            pagerScrollView.panGestureRecognizer.require(toFail: dismissPan)
        }

        let initial = context.coordinator.makePage(at: currentIndex)
        pager.setViewControllers([initial], direction: .forward, animated: false)
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self

        if let currentVC = pager.viewControllers?.first as? PhotoPageViewController {
            currentVC.setCheckerboardVisible(showCheckerboard)
            if !context.coordinator.isTransitioning &&
                currentVC.pageIndex != currentIndex &&
                currentIndex >= 0 &&
                currentIndex < items.count {
                let direction: UIPageViewController.NavigationDirection = currentIndex > currentVC.pageIndex ? .forward : .reverse
                let animated = abs(currentIndex - currentVC.pageIndex) == 1
                let targetVC = context.coordinator.makePage(at: currentIndex)
                pager.setViewControllers([targetVC], direction: direction, animated: animated)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PhotosPageViewController
        weak var pageViewController: UIPageViewController?
        fileprivate var dismissPan: UIPanGestureRecognizer?
        var isTransitioning = false

        init(parent: PhotosPageViewController) {
            self.parent = parent
        }

        func makePage(at index: Int) -> PhotoPageViewController {
            let clamped = min(max(0, index), parent.items.count - 1)
            let item = parent.items[clamped]
            return PhotoPageViewController(
                pageIndex: clamped,
                item: item,
                showCheckerboard: parent.showCheckerboard,
                smbReader: parent.smbReader,
                onSingleTap: { [weak self] in
                    self?.parent.onSingleTap()
                },
                onImageDecoded: { [weak self] id, meta in
                    self?.parent.onImageDecoded(id, meta)
                }
            )
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? PhotoPageViewController, vc.pageIndex > 0 else {
                return nil
            }
            return makePage(at: vc.pageIndex - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? PhotoPageViewController, vc.pageIndex + 1 < parent.items.count else {
                return nil
            }
            return makePage(at: vc.pageIndex + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            willTransitionTo pendingViewControllers: [UIViewController]
        ) {
            isTransitioning = true
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            isTransitioning = false
            guard completed,
                  let currentVC = pageViewController.viewControllers?.first as? PhotoPageViewController else {
                return
            }
            if parent.currentIndex != currentVC.pageIndex {
                parent.currentIndex = currentVC.pageIndex
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPan,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return true
            }
            if isTransitioning {
                return false
            }
            let isAtMinZoom = (pageViewController?.viewControllers?.first as? PhotoPageViewController)?.isAtMinimumZoom ?? true
            guard isAtMinZoom else {
                return false
            }
            let vel = pan.velocity(in: pan.view?.window)
            return abs(vel.y) > abs(vel.x) * 1.15
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            let coordSpace = gesture.view?.window
            let translation = gesture.translation(in: coordSpace)
            let velocity = gesture.velocity(in: coordSpace)

            switch gesture.state {
            case .changed:
                let progress = min(1.0, abs(translation.y) / 240.0)
                parent.onDismissDragChanged(CGSize(width: translation.x * 0.35, height: translation.y), progress)
            case .ended:
                let sameDirectionFlick = (velocity.y * translation.y >= 0) && abs(velocity.y) > 550
                let fastFlickFromStart = abs(translation.y) < 30 && abs(velocity.y) > 650
                let farEnoughWithoutReverseFlick = abs(translation.y) > 90 && !(velocity.y * translation.y < 0 && abs(velocity.y) > 350)
                let shouldDismiss = sameDirectionFlick || fastFlickFromStart || farEnoughWithoutReverseFlick
                let direction: CGFloat = translation.y != 0 ? (translation.y > 0 ? 1 : -1) : (velocity.y >= 0 ? 1 : -1)
                parent.onDismissDragEnded(shouldDismiss, direction)
            case .cancelled, .failed:
                parent.onDismissDragEnded(false, 1)
            default:
                break
            }
        }
    }
}

@MainActor
private final class PhotoPageViewController: UIViewController {
    let pageIndex: Int
    private let item: AssetItem
    private let smbReader: SMBPooledReader?
    private let scrollView = ZoomablePhotoScrollView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()
    private var loadTask: Task<Void, Never>?

    private let onImageDecoded: (String, DecodedImageMeta) -> Void

    var isAtMinimumZoom: Bool {
        scrollView.isAtMinimumZoom
    }

    init(
        pageIndex: Int,
        item: AssetItem,
        showCheckerboard: Bool,
        smbReader: SMBPooledReader? = nil,
        onSingleTap: @escaping () -> Void,
        onImageDecoded: @escaping (String, DecodedImageMeta) -> Void
    ) {
        self.pageIndex = pageIndex
        self.item = item
        self.smbReader = smbReader
        self.onImageDecoded = onImageDecoded
        super.init(nibName: nil, bundle: nil)

        scrollView.setCheckerboardVisible(showCheckerboard)
        scrollView.onSingleTap = onSingleTap
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        errorLabel.text = "Unable to Load Image"
        errorLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        errorLabel.font = .preferredFont(forTextStyle: .subheadline)
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        // Show cached thumbnail immediately so there is no blank flash while full-res decodes.
        let thumbKey = ThumbnailCache.cacheKey(for: item, maxPixelSize: 260)
        if let cached = ThumbnailCache.shared.image(forKey: thumbKey) {
            scrollView.setImage(cached, preserveZoom: false)
        } else {
            spinner.startAnimating()
        }

        let targetItem = item
        let reader = smbReader
        loadTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (UIImage, DecodedImageMeta)? in
                guard !Task.isCancelled else { return nil }
                return ThumbnailCache.downsampleFullscreen(from: targetItem, maxPixelSize: 2560, smbReader: reader)
            }.value

            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            if let (image, meta) = decoded {
                self.errorLabel.isHidden = true
                self.scrollView.setImage(image, preserveZoom: true)
                self.onImageDecoded(targetItem.id, meta)
            } else if self.scrollView.currentImage == nil {
                self.errorLabel.isHidden = false
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scrollView.resetZoom()
    }

    func setCheckerboardVisible(_ visible: Bool) {
        scrollView.setCheckerboardVisible(visible)
    }
}

@MainActor
private final class ZoomablePhotoScrollView: UIScrollView, UIScrollViewDelegate {
    var onSingleTap: (() -> Void)?

    private let imageView = UIImageView()
    private var lastLaidOutBounds: CGSize = .zero
    private var checkerboardVisible = false

    var isAtMinimumZoom: Bool {
        zoomScale <= minimumZoomScale + 0.02
    }

    private static let checkerboardColor: UIColor = {
        let tileSize: CGFloat = 16
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: tileSize * 2, height: tileSize * 2))
        let tile = renderer.image { ctx in
            UIColor(white: 0.22, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: tileSize * 2, height: tileSize * 2))
            UIColor(white: 0.32, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: tileSize, height: tileSize))
            ctx.fill(CGRect(x: tileSize, y: tileSize, width: tileSize, height: tileSize))
        }
        return UIColor(patternImage: tile)
    }()

    var currentImage: UIImage? {
        imageView.image
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        delegate = self
        minimumZoomScale = 1.0
        maximumZoomScale = 5.0
        bouncesZoom = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    func setImage(_ image: UIImage, preserveZoom: Bool) {
        let wasZoomed = preserveZoom && zoomScale > minimumZoomScale + 0.01
        imageView.image = image
        if !wasZoomed {
            lastLaidOutBounds = .zero
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    func setCheckerboardVisible(_ visible: Bool) {
        checkerboardVisible = visible
        imageView.backgroundColor = visible ? Self.checkerboardColor : .clear
    }

    func resetZoom() {
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: false)
        }
        centerImageView()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if lastLaidOutBounds != bounds.size {
            configureLayoutForCurrentBounds()
        } else {
            centerImageView()
        }
    }

    private func configureLayoutForCurrentBounds() {
        guard let img = imageView.image, img.size.width > 0, img.size.height > 0 else { return }
        let viewSize = bounds.size
        guard viewSize.width > 0, viewSize.height > 0 else { return }

        lastLaidOutBounds = viewSize
        zoomScale = 1.0

        let fitScale = min(viewSize.width / img.size.width, viewSize.height / img.size.height)
        let fittedW = min(viewSize.width, max(1, floor(img.size.width * fitScale)))
        let fittedH = min(viewSize.height, max(1, floor(img.size.height * fitScale)))

        let nativeW = img.size.width * img.scale
        let nativeH = img.size.height * img.scale
        let nativeBoost = max(nativeW / fittedW, nativeH / fittedH)
        minimumZoomScale = 1.0
        maximumZoomScale = min(12.0, max(4.0, nativeBoost * 2.0))

        imageView.transform = .identity
        imageView.frame = CGRect(x: 0, y: 0, width: fittedW, height: fittedH)
        contentSize = CGSize(width: fittedW, height: fittedH)
        centerImageView()
    }

    private func centerImageView() {
        let boundsSize = bounds.size
        let contentW = contentSize.width
        let contentH = contentSize.height
        let offsetX = max(0, (boundsSize.width - contentW) * 0.5)
        let offsetY = max(0, (boundsSize.height - contentH) * 0.5)
        imageView.center = CGPoint(x: contentW * 0.5 + offsetX, y: contentH * 0.5 + offsetY)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    // MARK: - Gestures

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.05 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }

        // Apple Photos double-tap behavior: zoom to fill screen or 2.5x on the tapped point.
        let fillScale: CGFloat
        if imageView.bounds.width > 0, imageView.bounds.height > 0 {
            fillScale = max(bounds.width / imageView.bounds.width, bounds.height / imageView.bounds.height)
        } else {
            fillScale = 2.5
        }
        let targetScale = min(maximumZoomScale, max(2.5, fillScale))
        let point = gesture.location(in: imageView)
        let w = bounds.width / targetScale
        let h = bounds.height / targetScale
        let zoomRect = CGRect(x: point.x - w * 0.5, y: point.y - h * 0.5, width: w, height: h)
        zoom(to: zoomRect, animated: true)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            guard !isAtMinimumZoom else { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}
#endif
