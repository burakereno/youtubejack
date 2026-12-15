import YouTubeJackCore

/// Keep shared requests alive across edits. A cancelled process holds its slot until it exits.
@MainActor
final class PlaylistAnalyzer {
    private var tasks: [String: Task<Void, Never>] = [:]
    private var pending: ArraySlice<String> = []
    private var wanted = Set<String>()
    private var receive: ((String, MediaInfo?) -> Void)?
    private var finished: (() -> Void)?

    func select(_ urls: [String], client: MetadataClient, receive: @escaping (String, MediaInfo?) -> Void,
                finished: @escaping () -> Void) {
        wanted = Set(urls)
        self.receive = receive
        self.finished = finished
        for (url, task) in tasks where !wanted.contains(url) { task.cancel() }
        pending = urls.filter { tasks[$0]?.isCancelled != false }[...]
        startNext(client)
    }

    func cancel() {
        wanted.removeAll()
        pending = []
        receive = nil
        finished = nil
        tasks.values.forEach { $0.cancel() }
    }

    private func startNext(_ client: MetadataClient) {
        if wanted.isEmpty {
            let completion = finished
            finished = nil
            receive = nil
            completion?()
            return
        }
        while tasks.count < 3, let url = pending.first, tasks[url] == nil {
            pending.removeFirst()
            tasks[url] = Task { [weak self] in
                let info = Task.isCancelled ? nil : try? await client.fetch(url).media
                guard let self else { return }
                tasks[url] = nil
                if !Task.isCancelled, wanted.remove(url) != nil { receive?(url, info) }
                startNext(client)
            }
        }
    }
}
