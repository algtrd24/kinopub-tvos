import AVKit
import OSLog
import SwiftUI
import UIKit

private let playerLog = Logger(subsystem: "com.kinopub.tv", category: "player")

extension Notification.Name {
    /// Плеер закрыт — экраны обновляют прогресс просмотра.
    static let kinopubPlaybackDidEnd = Notification.Name("kinopub.playbackDidEnd")
}

/// Полноэкранный нативный плеер tvOS (AVPlayerViewController): транспортная
/// панель, дорожки/субтитры, инфо-панель и жесты пульта Siri Remote — из коробки.
/// Прогресс отправляется на kino.watch, в конце серии предлагается следующая.
@MainActor
final class PlayerCoordinator: NSObject, ObservableObject {
    /// Идёт подготовка к воспроизведению (догрузка карточки, поиск ссылки).
    @Published var preparing = false
    @Published var preparingTitle: String?
    @Published var preparingArtwork: URL?
    @Published var errorMessage: String?
    /// Плеер на экране — фоновые трейлеры должны молчать и стоять.
    @Published private(set) var presenting = false

    weak var api: APIClient?

    private var player: AVPlayer?
    private var controller: AVPlayerViewController?
    private var current: PlayRequest?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var ticks = 0

    var isActive: Bool { controller != nil }

    // MARK: - Preparing

    func beginPreparing(title: String?, artwork: URL?) -> Bool {
        guard !preparing, controller == nil else { return false }
        preparing = true
        preparingTitle = title
        preparingArtwork = artwork
        return true
    }

    func cancelPreparing(error: String? = nil) {
        preparing = false
        preparingTitle = nil
        preparingArtwork = nil
        errorMessage = error
    }

    // MARK: - Open / close

    func open(_ request: PlayRequest) {
        preparing = false
        preparingTitle = nil
        preparingArtwork = nil

        if controller != nil {
            load(request)
            return
        }

        let player = AVPlayer()
        player.allowsExternalPlayback = true
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.allowedSubtitleOptionLanguages = ["ru", "en", "uk"]

        self.player = player
        self.controller = controller
        presenting = true
        installObservers()
        load(request)

        guard let presenter = Self.topViewController() else {
            presenting = false
            teardown()
            return
        }
        presenter.present(controller, animated: true)
    }

    func close() {
        guard let controller else { return }
        controller.dismiss(animated: true) { [weak self] in
            self?.teardown()
        }
    }

    // MARK: - Loading items

    private func load(_ request: PlayRequest) {
        if current != nil { sendMark() }
        guard let player else { return }

        current = request
        ticks = 0
        controller?.contextualActions = []

        let item = AVPlayerItem(url: request.url)
        item.externalMetadata = metadata(for: request, artwork: nil)
        player.replaceCurrentItem(with: item)

        playerLog.info("load \(request.title, privacy: .public) \(request.subtitle ?? "", privacy: .public) startAt=\(request.startAt ?? 0) upNext=\(request.upNext.count)")
        if let start = request.startAt, start > 5 {
            let time = CMTime(seconds: start, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] _ in
                player?.play()
            }
        } else {
            player.play()
        }

        if let artworkURL = request.artwork {
            Task { [weak self, weak item] in
                guard let image = await ImageCache.shared.load(artworkURL),
                      let item, let self, self.player?.currentItem === item else { return }
                item.externalMetadata = self.metadata(for: request, artwork: image)
            }
        }
    }

    private func metadata(for request: PlayRequest, artwork: UIImage?) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        items.append(Self.metadataItem(.commonIdentifierTitle, request.title as NSString))

        var subtitleParts: [String] = []
        if let subtitle = request.subtitle, !subtitle.isEmpty { subtitleParts.append(subtitle) }
        if let episode = request.episodeTitle, !episode.isEmpty { subtitleParts.append(episode) }
        if !subtitleParts.isEmpty {
            items.append(Self.metadataItem(.iTunesMetadataTrackSubTitle, subtitleParts.joined(separator: " · ") as NSString))
        }
        if let plot = request.plot, !plot.isEmpty {
            items.append(Self.metadataItem(.commonIdentifierDescription, plot as NSString))
        }
        if let artwork, let data = artwork.jpegData(compressionQuality: 0.85) {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierArtwork
            item.value = data as NSData
            item.dataType = kCMMetadataBaseDataType_JPEG as String
            item.extendedLanguageTag = "und"
            items.append(item.copy() as! AVMetadataItem)
        }
        return items
    }

    private static func metadataItem(_ identifier: AVMetadataIdentifier, _ value: NSString) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        item.extendedLanguageTag = "und"
        return item.copy() as! AVMetadataItem
    }

    // MARK: - Observers

    private func installObservers() {
        guard let player else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let item = note.object as? AVPlayerItem,
                      item === self.player?.currentItem else { return }
                self.didFinishItem()
            }
        }
    }

    private func tick() {
        guard let player, player.timeControlStatus == .playing else { return }
        ticks += 1
        // Прогресс на сервер — раз в 15 секунд воспроизведения.
        if ticks % 15 == 0 { sendMark() }
        updateUpNextAction()
    }

    /// Кнопка «Следующая серия» с момента, когда серия уже считается досмотренной (титры).
    private func updateUpNextAction() {
        guard let controller, let current, let next = current.upNext.first,
              let item = player?.currentItem else { return }
        let duration = item.duration.seconds
        let time = item.currentTime().seconds
        guard duration.isFinite, duration > 60 else { return }

        let shouldShow = duration - time <= WatchRule.endTolerance(duration)
        if shouldShow, controller.contextualActions.isEmpty {
            let title = next.subtitle.map { "Следующая серия · \($0)" } ?? "Следующая серия"
            controller.contextualActions = [
                UIAction(title: title, image: UIImage(systemName: "forward.end.fill")) { [weak self] _ in
                    self?.playNext()
                },
            ]
        } else if !shouldShow, !controller.contextualActions.isEmpty {
            controller.contextualActions = []
        }
    }

    private func didFinishItem() {
        if let current, let id = current.itemID, let duration = player?.currentItem?.duration.seconds, duration.isFinite {
            let api = self.api
            let video = current.video
            let season = current.season
            Task { try? await api?.markWatch(id: id, time: Int(duration), video: video, season: season) }
        }
        if current?.upNext.isEmpty == false {
            playNext(markCurrent: false)
        } else {
            close()
        }
    }

    private func playNext(markCurrent: Bool = true) {
        guard var queue = current?.upNext, !queue.isEmpty else { return }
        var next = queue.removeFirst()
        next.upNext = queue
        if !markCurrent { current = nil }
        load(next)
    }

    // MARK: - Watch progress sync

    private func sendMark() {
        guard let current, let id = current.itemID, let player else { return }
        let time = Int(player.currentTime().seconds)
        guard time > 0 else { return }
        let video = current.video
        let season = current.season
        let api = self.api
        Task { try? await api?.markWatch(id: id, time: time, video: video, season: season) }
    }

    private func teardown() {
        guard controller != nil || player != nil else { return }
        sendMark()
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        controller = nil
        current = nil
        presenting = false
        NotificationCenter.default.post(name: .kinopubPlaybackDidEnd, object: nil)
    }

    // MARK: - Helpers

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
}

extension PlayerCoordinator: AVPlayerViewControllerDelegate {
    nonisolated func playerViewControllerDidEndDismissalTransition(_ playerViewController: AVPlayerViewController) {
        Task { @MainActor in self.teardown() }
    }
}
