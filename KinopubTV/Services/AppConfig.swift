import Foundation

/// Централизованная конфигурация приложения.
///
/// Базовый адрес API по умолчанию — `https://api.kinopub.com` (API сервиса kino.watch).
/// Его можно переопределить в разделе «Профиль» (ключ UserDefaults `kinopub.apiBase`)
/// или переменной окружения `KINOPUB_API_BASE` при запуске из Xcode.
enum AppConfig {
    // Local patch: kinopub.com is a parked domain not run by the service; only the real API host
    // may receive the access token.
    static let defaultAPIBase = "https://api.service-kp.com"

    static let knownAPIBases = [defaultAPIBase]

    private static let resolvedKey = "kinopub.resolvedApiBase"

    /// Явно заданный адрес (переменная окружения или настройка).
    static var overrideAPIBase: String? {
        if let env = ProcessInfo.processInfo.environment["KINOPUB_API_BASE"], !env.isEmpty {
            return env
        }
        if let stored = UserDefaults.standard.string(forKey: "kinopub.apiBase"), !stored.isEmpty {
            return stored
        }
        return nil
    }

    static var apiBase: String {
        overrideAPIBase
            ?? UserDefaults.standard.string(forKey: resolvedKey)
            ?? defaultAPIBase
    }

    @MainActor private static var resolveTask: Task<Void, Never>?

    /// Однократно (за запуск) выбирает доступный адрес API.
    @MainActor
    static func resolveAPIBase() async {
        guard overrideAPIBase == nil else { return }
        if let resolveTask { return await resolveTask.value }
        let task = Task {
            let current = apiBase
            let candidates = [current] + knownAPIBases.filter { $0 != current }
            // Опрашиваем все адреса параллельно и берём первый ответивший.
            let winner = await withTaskGroup(of: String?.self) { group -> String? in
                for base in candidates {
                    group.addTask { await isReachable(base) ? base : nil }
                }
                for await result in group {
                    if let result {
                        group.cancelAll()
                        return result
                    }
                }
                return nil
            }
            if let winner {
                UserDefaults.standard.set(winner, forKey: resolvedKey)
            }
        }
        resolveTask = task
        await task.value
    }

    /// Любой HTTP-ответ означает, что хост жив (405 на GET — норма).
    private static func isReachable(_ base: String) async -> Bool {
        guard let url = URL(string: "\(base)/oauth2/device") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return response is HTTPURLResponse
    }

    /// Ключ TMDB (v3) — нужен только для русских логотипов.
    static var tmdbAPIKey: String? {
        if let env = ProcessInfo.processInfo.environment["KINOPUB_TMDB_KEY"], !env.isEmpty {
            return env
        }
        if let stored = UserDefaults.standard.string(forKey: "kinopub.tmdbKey"), !stored.isEmpty {
            return stored
        }
        return nil
    }

    /// Предпочитаемое качество видео (максимальная высота кадра). 0 — максимальное доступное.
    static var preferredQuality: Int {
        get { UserDefaults.standard.integer(forKey: "kinopub.quality") }
        set { UserDefaults.standard.set(newValue, forKey: "kinopub.quality") }
    }

    static let qualityOptions: [(value: Int, title: String)] = [
        (0, "Максимальное"),
        (2160, "4K (2160p)"),
        (1080, "1080p"),
        (720, "720p"),
        (480, "480p"),
    ]
}
