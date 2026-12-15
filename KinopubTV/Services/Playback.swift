import Foundation

/// Сборка запросов на воспроизведение: фильм, серия с очередью следующих,
/// продолжение из истории.
@MainActor
enum Playback {
    /// Досмотрено = `progress` равен 1: до конца осталось меньше `WatchRule.endTolerance`.
    static let watchedThreshold = 1.0

    // MARK: - Movies

    static func movieRequest(_ item: KinopubItem, logo: URL?, fromStart: Bool = false) -> PlayRequest? {
        guard let video = item.videos?.first, let url = video.files?.preferredURL else { return nil }
        let resume = !fromStart && video.progress > 0.01 && video.progress < watchedThreshold
        return PlayRequest(
            id: item.id,
            title: item.russianTitle,
            url: url,
            logo: logo,
            artwork: item.bestPoster,
            subtitle: item.year.map(String.init),
            plot: item.plot,
            startAt: resume ? Double(video.watchTime) : nil,
            itemID: item.id,
            video: 1
        )
    }

    // MARK: - Series

    struct EpisodeRef: Hashable {
        let season: Int
        let episode: Int
    }

    /// Все серии сериала по порядку.
    static func allEpisodes(_ item: KinopubItem) -> [(season: Season, episode: Season.Episode)] {
        (item.seasons ?? [])
            .sorted { $0.number < $1.number }
            .flatMap { season in
                (season.episodes ?? [])
                    .sorted { $0.number < $1.number }
                    .map { (season, $0) }
            }
    }

    /// Серия, с которой стоит продолжить: первая недосмотренная после
    /// последней просмотренной, иначе первая.
    static func nextEpisode(_ item: KinopubItem) -> EpisodeRef? {
        let episodes = allEpisodes(item)
        guard !episodes.isEmpty else { return nil }
        if let inProgress = episodes.last(where: { $0.episode.progress > 0.01 && $0.episode.progress < watchedThreshold }) {
            return EpisodeRef(season: inProgress.season.number, episode: inProgress.episode.number)
        }
        if let lastWatched = episodes.lastIndex(where: { $0.episode.progress >= watchedThreshold }) {
            let next = episodes.index(after: lastWatched)
            if next < episodes.endIndex {
                return EpisodeRef(season: episodes[next].season.number, episode: episodes[next].episode.number)
            }
        }
        let first = episodes[0]
        return EpisodeRef(season: first.season.number, episode: first.episode.number)
    }

    static func episodeRequest(_ item: KinopubItem, season: Season, episode: Season.Episode, logo: URL?, resume: Bool = true) -> PlayRequest? {
        guard let url = episode.files?.preferredURL else { return nil }
        let shouldResume = resume && episode.progress > 0.01 && episode.progress < watchedThreshold
        return PlayRequest(
            id: episode.id,
            title: item.russianTitle,
            url: url,
            logo: logo,
            artwork: episode.thumbnailURL ?? item.bestPoster,
            subtitle: "S\(season.number) · E\(episode.number)",
            episodeTitle: episode.russianTitle,
            plot: item.plot,
            startAt: shouldResume ? Double(episode.watchTime) : nil,
            itemID: item.id,
            season: season.number,
            video: episode.number
        )
    }

    /// Серия + очередь всех следующих серий (для «Следующая серия»).
    static func seriesRequest(_ item: KinopubItem, from ref: EpisodeRef, logo: URL?, startAt: Double? = nil) -> PlayRequest? {
        let episodes = allEpisodes(item)
        guard let index = episodes.firstIndex(where: { $0.season.number == ref.season && $0.episode.number == ref.episode }),
              var request = episodeRequest(item, season: episodes[index].season, episode: episodes[index].episode, logo: logo)
        else { return nil }
        if let startAt { request.startAt = startAt > 5 ? startAt : nil }
        request.upNext = episodes[(index + 1)...].prefix(30).compactMap {
            episodeRequest(item, season: $0.season, episode: $0.episode, logo: logo, resume: false)
        }
        return request
    }

    // MARK: - Entry points

    /// «Смотреть» с карточки, по которой ещё нет полной информации.
    static func play(_ item: KinopubItem, api: APIClient, player: PlayerCoordinator) {
        guard player.beginPreparing(title: item.russianTitle, artwork: item.widePoster) else { return }
        Task {
            let full = (try? await api.item(id: item.id)) ?? item
            let logo = await MetadataService.shared.artwork(for: full)?.logo
            let request: PlayRequest?
            if full.isSeries {
                request = nextEpisode(full).flatMap { seriesRequest(full, from: $0, logo: logo) }
            } else {
                request = movieRequest(full, logo: logo)
            }
            if let request {
                player.open(request)
            } else {
                player.cancelPreparing(error: "Видео пока недоступно")
            }
        }
    }

    /// Продолжить с места из истории просмотров.
    static func resume(_ entry: HistoryEntry, api: APIClient, player: PlayerCoordinator) {
        guard player.beginPreparing(title: entry.item.russianTitle, artwork: entry.thumbnail) else { return }
        Task {
            let full = (try? await api.item(id: entry.item.id)) ?? entry.item
            let logo = await MetadataService.shared.artwork(for: full)?.logo
            let finished = entry.progress >= watchedThreshold
            var request: PlayRequest?

            if full.isSeries {
                let ref = EpisodeRef(season: entry.media?.snumber ?? 0, episode: entry.media?.number ?? 0)
                if finished {
                    // Серия досмотрена — сразу следующая.
                    request = nextEpisode(full).flatMap { seriesRequest(full, from: $0, logo: logo) }
                } else {
                    request = seriesRequest(full, from: ref, logo: logo, startAt: Double(entry.time ?? 0))
                        ?? nextEpisode(full).flatMap { seriesRequest(full, from: $0, logo: logo) }
                }
            } else {
                request = movieRequest(full, logo: logo, fromStart: true)
                if !finished, let time = entry.time, time > 5 {
                    request?.startAt = Double(time)
                }
            }

            if let request {
                player.open(request)
            } else {
                player.cancelPreparing(error: "Видео пока недоступно")
            }
        }
    }

    static func trailer(_ item: KinopubItem, logo: URL?, player: PlayerCoordinator) {
        guard let url = item.trailerURL else { return }
        player.open(PlayRequest(
            id: item.id,
            title: item.russianTitle,
            url: url,
            logo: logo,
            artwork: item.bestPoster,
            subtitle: "Трейлер"
        ))
    }
}
