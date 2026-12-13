import Combine
import Foundation

@MainActor
final class SongCommentsStore: ObservableObject {
    typealias Loader = @MainActor (Int, SongCommentSort, Int, Double) async throws -> SongCommentsPage
    /// The track's ID on another platform.
    typealias Locator = @MainActor (MusicProvider) async throws -> Int

    let trackID: Int
    /// Platforms the comments can be read on, the track's own included.
    let providers: [MusicProvider]
    /// The platform whose comments are shown.
    @Published private(set) var provider: MusicProvider
    @Published private(set) var sort: SongCommentSort = .hot
    @Published private(set) var comments: [SongComment] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var hasMore = false
    @Published private(set) var errorMessage: String?
    /// The shown platform answered without this song.
    @Published private(set) var isUnavailable = false
    @Published private(set) var refreshError: String?
    @Published private(set) var loadMoreError: String?
    @Published private(set) var busyCommentIDs: Set<Int> = []
    @Published private(set) var isSubmitting = false
    @Published var actionError: String?
    @Published var draft = ""
    @Published var replyingTo: SongComment?

    private let loader: Loader
    private let locator: Locator
    /// The track's ID on each platform found so far, its own included.
    private var sources: [MusicProvider: Int]
    private var generation = UUID()
    private var offset = 0
    private var before: Double = 0
    private var hasAccountContext = false
    private var accountContext: Int?

    init(trackID: Int, provider: MusicProvider = .netease, providers: [MusicProvider]? = nil,
         locator: @escaping Locator = { throw SongCommentSources.Failure.notFound($0) },
         loader: @escaping Loader = {
        // A platform's ID carries its platform, so each request goes there.
        try await MusicLibrary.songComments(id: $0, sort: $1, offset: $2, before: $3)
    }) {
        self.trackID = trackID
        self.provider = provider
        self.providers = providers ?? [provider]
        self.sources = [provider: trackID]
        self.locator = locator
        self.loader = loader
    }

    convenience init(track: Track) {
        let sources = SongCommentSources.shared
        self.init(trackID: track.id, provider: track.provider, providers: sources.providers(for: track),
                  locator: { try await sources.version(of: track, on: $0) })
    }

    /// The shown platform's ID for the track; nil until it is found there.
    var sourceID: Int? { sources[provider] }
    /// Only NetEase takes likes, replies and new comments.
    var acceptsChanges: Bool { provider.supports(.commentChanges) && sourceID != nil }

    func select(platform: MusicProvider) async {
        guard platform != provider, providers.contains(platform), !isSubmitting else { return }
        provider = platform
        // A reply or draft was meant for the other platform's thread.
        resetComposer()
        resetList()
        await reload()
    }

    func select(_ sort: SongCommentSort) async {
        guard self.sort != sort else { return }
        self.sort = sort
        resetList()
        await reload()
    }

    func resetComposer() {
        draft = ""
        replyingTo = nil
        actionError = nil
    }

    func open(accountID: Int?) async {
        if !hasAccountContext || accountContext != accountID {
            resetComposer()
            resetList()
            accountContext = accountID
            hasAccountContext = true
        }
        await reload()
    }

    /// Updates the tracked account after a platform switch without re-fetching.
    func syncAccountContext(_ accountID: Int?) {
        accountContext = accountID
        hasAccountContext = true
    }

    func reload() async {
        let request = UUID()
        generation = request
        errorMessage = nil
        isUnavailable = false
        refreshError = nil
        loadMoreError = nil
        isLoadingMore = false
        isLoading = true
        defer { if generation == request { isLoading = false } }
        let platform = provider
        do {
            let id: Int
            if let known = sources[platform] {
                id = known
            } else {
                id = try await locator(platform)
                guard !Task.isCancelled, generation == request else { return }
                sources[platform] = id
            }
            let page = try await loader(id, sort, 0, 0)
            guard !Task.isCancelled, generation == request else { return }
            // Replace only after success. Clearing the mounted ScrollView's
            // data first can destroy its refresh task and leave an empty list.
            resetList()
            append(page)
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            isUnavailable = error is SongCommentSources.Failure
            if comments.isEmpty { errorMessage = error.localizedDescription }
            else { refreshError = error.localizedDescription }
        }
    }

    private func resetList() {
        comments = []
        offset = 0
        before = 0
        hasMore = false
    }

    func loadMore() async {
        guard hasMore, !isLoading, !isLoadingMore, let id = sourceID else { return }
        let request = generation
        isLoadingMore = true
        loadMoreError = nil
        defer { if generation == request { isLoadingMore = false } }
        do {
            let page = try await loader(id, sort, offset, before)
            guard !Task.isCancelled, generation == request else { return }
            append(page)
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            loadMoreError = error.localizedDescription
        }
    }

    private func append(_ page: SongCommentsPage) {
        let incoming = page.items(for: sort)
        var seen = Set(comments.map(\.id))
        let unique = incoming.filter { seen.insert($0.id).inserted }
        comments.append(contentsOf: unique)
        offset += incoming.count
        // Deep pagination uses the last comment's server timestamp.
        before = offset >= 5000 ? (incoming.last?.time ?? before) : 0
        hasMore = !unique.isEmpty && (page.more ?? page.hasMore ?? (incoming.count >= 20))
    }

    func toggleLike(_ comment: SongComment) async {
        guard !busyCommentIDs.contains(comment.id), acceptsChanges, let trackID = sourceID else { return }
        let authentication = MusicProviderContext.shared.authenticationKey
        busyCommentIDs.insert(comment.id)
        defer { busyCommentIDs.remove(comment.id) }
        do {
            try await MusicLibrary.likeSongComment(trackID: trackID, commentID: comment.id, like: !comment.liked)
            guard authentication == MusicProviderContext.shared.authenticationKey else { return }
            if let index = comments.firstIndex(where: { $0.id == comment.id }) {
                comments[index].liked = !comment.liked
                comments[index].likedCount = max(0, comment.likedCount + (comment.liked ? -1 : 1))
            }
        } catch {
            if authentication == MusicProviderContext.shared.authenticationKey {
                actionError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func send() async -> Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSubmitting, acceptsChanges, let trackID = sourceID else { return false }
        let authentication = MusicProviderContext.shared.authenticationKey
        let replyID = replyingTo?.id
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            try await MusicLibrary.sendSongComment(trackID: trackID, content: text, replyingTo: replyID)
            guard authentication == MusicProviderContext.shared.authenticationKey else { return false }
            draft = ""
            replyingTo = nil
            if sort != .latest {
                sort = .latest
                resetList()
            }
            await reload()
            return true
        } catch {
            if authentication == MusicProviderContext.shared.authenticationKey {
                actionError = error.localizedDescription
            }
            return false
        }
    }

    func delete(_ comment: SongComment) async {
        guard !busyCommentIDs.contains(comment.id), acceptsChanges, let trackID = sourceID else { return }
        let authentication = MusicProviderContext.shared.authenticationKey
        busyCommentIDs.insert(comment.id)
        defer { busyCommentIDs.remove(comment.id) }
        do {
            try await MusicLibrary.deleteSongComment(trackID: trackID, commentID: comment.id)
            guard authentication == MusicProviderContext.shared.authenticationKey else { return }
            comments.removeAll { $0.id == comment.id }
            offset = max(0, offset - 1)
            // Removing a visible row changes the next server offset.
            await reload()
        } catch {
            if authentication == MusicProviderContext.shared.authenticationKey {
                actionError = error.localizedDescription
            }
        }
    }
}
