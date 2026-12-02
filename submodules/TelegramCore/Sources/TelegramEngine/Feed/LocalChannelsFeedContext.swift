import Foundation
import Postbox
import SwiftSignalKit

/// How many channels the local feed follows (the most recently active ones), and how many of each one's latest
/// posts it shows: the first window, each Load older step, and the most it ever asks for.
private let localFeedChannelLimit = 40
private let localFeedInitialPostsPerChannel = 10
private let localFeedPostsPerChannelStep = 10
private let localFeedMaxPostsPerChannel = 60
private let configuredFeedConcurrentRequests = 4
/// The window the screen gets (the server feed's pages are this size too): the newest posts of the merged list,
/// grown by a page on Load older. The rows beyond it stay merged but unlisted, so the list never holds every
/// channel's every loaded post at once.
private let localFeedWindowPage = 100
/// Channel histories arrive one hole at a time: updates within this interval are merged into one window.
private let localFeedCoalesceInterval: Double = 0.4
/// The local feed's own read mark, apart from the server feed's filters (which are never negative).
let localChannelsFeedFilterId: Int32 = -1

/// One followed channel's latest posts.
private final class LocalFeedChannel {
    let disposable = MetaDisposable()
    let request = MetaDisposable()
    /// Nil until its history view first arrives.
    var posts: [FeedPageMessage]?
    /// The view reaches the channel's first post: nothing older is left to load.
    var isExhausted = false
    var hasEarlierCachedMessages = false
}

private struct LocalFeedSnapshot {
    let posts: [FeedPageMessage]
    let isExhausted: Bool
    let hasEarlierCachedMessages: Bool
    let hasLatestHole: Bool
    let windowHole: ClosedRange<Int32>?
}

/// The Added feed built on the device, without the server's feed: the latest posts of the subscribed broadcast
/// channels (the chat list's, main and archived), merged by date, newest first. Each channel's history is a plain
/// Postbox view: its holes are filled with `messages.getHistory`, but the channel is never polled (these are the
/// chat list's channels, whose new posts arrive as the chat list's do), so 40 channels cost the server nothing
/// while the feed is open. "Older" asks every channel for more of its posts; there is never anything "newer" than
/// the window, which is live.
final class LocalChannelsFeedContextImpl: AddedFeedContextSource {
    private let queue: Queue
    /// The chat lists' flattening and the posts' merge run here, off `queue` (the main queue).
    private let workQueue = Queue()
    private let account: Account
    private let configuredChannelIds: Signal<[PeerId], NoError>?
    private let readFilterId: Int32

    private struct HistoryRequest: Equatable {
        let upperId: Int32
        let lowerId: Int32
        let count: Int
    }

    private static let latestRequest = HistoryRequest(upperId: .max, lowerId: 1, count: localFeedInitialPostsPerChannel)
    private var pendingHistory: [PeerId: HistoryRequest] = [:]
    private var activeHistory: [PeerId: HistoryRequest] = [:]
    private var waitingForSnapshots = Set<PeerId>()
    private var wantsOlderWhenIdle = false
    private var didDiscoverChannels = false
    private var historyWaitTimer: SwiftSignalKit.Timer?
    private var historyWaitExpired = false
    private var allowsHistoryRequests = false
    private let visibilityDisposable = MetaDisposable()

    private var isHistoryIdle: Bool {
        return self.pendingHistory.isEmpty && self.activeHistory.isEmpty && self.waitingForSnapshots.isEmpty
    }

    private var state: AddedFeedContext.State
    private let statePromise = Promise<AddedFeedContext.State>()

    private var postsPerChannel = localFeedInitialPostsPerChannel
    private var windowSize = localFeedWindowPage
    private var channelIds: [PeerId] = []
    private var channels: [PeerId: LocalFeedChannel] = [:]
    private var merged: [EngineFeedEntry] = []
    private var mergeGeneration = 0
    private var hasPendingPosts = false
    private var coalesceTimer: SwiftSignalKit.Timer?
    private var hasReadState = false
    private var pendingReadPosition: EngineFeedPosition?
    private var readTimer: SwiftSignalKit.Timer?

    private let readStateDisposable = MetaDisposable()
    private let channelsDisposable = MetaDisposable()
    private let readWriteDisposable = MetaDisposable()

    var stateSignal: Signal<AddedFeedContext.State, NoError> {
        return self.statePromise.get()
    }

    init(queue: Queue, account: Account, configuredChannelIds: Signal<[PeerId], NoError>? = nil, readFilterId: Int32 = localChannelsFeedFilterId, allowsHistoryRequests: Signal<Bool, NoError>? = nil) {
        self.queue = queue
        self.account = account
        self.configuredChannelIds = configuredChannelIds
        self.readFilterId = readFilterId
        self.state = AddedFeedContext.State(entries: [], hasNewer: false, hasOlder: true, readMaxPosition: nil, newestKnownPosition: nil, isLoadingInitial: true, isLoadingNewer: false, isLoadingOlder: false, hasError: false, windowGeneration: 0, windowAnchor: .readMark, windowReadMarkPosition: nil)
        self.pushState()

        if let allowsHistoryRequests {
            self.visibilityDisposable.set((allowsHistoryRequests |> deliverOn(queue)).start(next: { [weak self] allowed in
                guard let self, self.allowsHistoryRequests != allowed else { return }
                self.allowsHistoryRequests = allowed
                self.pumpHistory()
                self.postsUpdated()
            }))
        }
        // The read mark first: the first window opens at it.
        let readStateKey = PostboxViewKey.cachedItem(feedReadStateEntryId(filterId: readFilterId))
        self.readStateDisposable.set((account.postbox.combinedView(keys: [readStateKey])
        |> deliverOn(queue)).start(next: { [weak self] views in
            guard let self else {
                return
            }
            if let readState = (views.views[readStateKey] as? CachedItemView)?.value?.get(FeedReadState.self), let advanced = advancedFeedReadPosition(current: self.state.readMaxPosition, candidate: readState.maxPosition) {
                self.state.readMaxPosition = advanced
            }
            if !self.hasReadState {
                self.hasReadState = true
                self.state.windowReadMarkPosition = self.state.readMaxPosition
                self.subscribeChannels()
            }
            self.pushState()
        }))
    }

    deinit {
        self.visibilityDisposable.dispose()
        self.readStateDisposable.dispose()
        self.channelsDisposable.dispose()
        for channel in self.channels.values {
            channel.disposable.dispose()
            channel.request.dispose()
        }
        self.readWriteDisposable.dispose()
        self.readTimer?.invalidate()
        self.coalesceTimer?.invalidate()
        self.historyWaitTimer?.invalidate()
        if self.configuredChannelIds != nil {
            self.commitRead()
        }
    }

    private func pushState() {
        if self.configuredChannelIds != nil {
            self.state.localUnreadCount = self.state.readMaxPosition.map { read in
                self.merged.prefix(while: { $0.position > read }).count
            } ?? self.merged.count
        }
        self.statePromise.set(.single(self.state))
    }

    /// The subscribed broadcast channels, most recently active first, from the main and archived chat lists.
    private func subscribeChannels() {
        if let ids = self.configuredChannelIds {
            self.channelsDisposable.set((ids
            |> distinctUntilChanged
            |> deliverOn(self.queue)).start(next: { [weak self] ids in
                guard let self else {
                    return
                }
                self.didDiscoverChannels = true
                var seen = Set<PeerId>()
                self.channelIds = ids.filter { seen.insert($0).inserted }
                self.updateChannelSubscriptions(resubscribe: false)
            }))
            return
        }
        let account = self.account
        let summaryComponents = ChatListEntrySummaryComponents()
        let groupIds: [PeerGroupId] = [.root, Namespaces.PeerGroup.archive]
        let channels = combineLatest(queue: self.workQueue, groupIds.map { groupId -> Signal<[(ChatListIndex, PeerId)], NoError> in
            return account.postbox.tailChatListView(groupId: groupId, filterPredicate: nil, count: 500, summaryComponents: summaryComponents, extractCachedData: nil, accountPeerId: account.peerId)
            |> map { view, _ -> [(ChatListIndex, PeerId)] in
                var result: [(ChatListIndex, PeerId)] = []
                for entry in view.entries {
                    if case let .MessageEntry(data) = entry, let channel = data.renderedPeer.peer as? TelegramChannel, case .broadcast = channel.info {
                        result.append((data.index, channel.id))
                    }
                }
                return result
            }
        })
        |> map { lists -> [PeerId] in
            let sorted = lists.flatMap { $0 }.sorted(by: { $0.0 > $1.0 })
            return Array(sorted.prefix(localFeedChannelLimit).map(\.1))
        }
        |> distinctUntilChanged
        self.channelsDisposable.set((channels
        |> deliverOn(self.queue)).start(next: { [weak self] channelIds in
            guard let self else {
                return
            }
            self.channelIds = channelIds
            self.updateChannelSubscriptions(resubscribe: false)
        }))
    }

    /// Follows each channel in `channelIds`: a channel that leaves the list is dropped and one that joins it is
    /// added, the others keep their views (a reorder changes nothing). `resubscribe` re-opens every view, for a
    /// new `postsPerChannel`.
    private func updateChannelSubscriptions(resubscribe: Bool) {
        let ids = Set(self.channelIds)
        if self.configuredChannelIds != nil {
            self.mergeGeneration += 1
            self.coalesceTimer?.invalidate()
            self.coalesceTimer = nil
            self.hasPendingPosts = false
        }
        for (peerId, channel) in self.channels where !ids.contains(peerId) || (resubscribe && self.configuredChannelIds == nil) {
            channel.disposable.dispose()
            channel.request.dispose()
            self.pendingHistory.removeValue(forKey: peerId)
            self.activeHistory.removeValue(forKey: peerId)
            self.waitingForSnapshots.remove(peerId)
            self.channels.removeValue(forKey: peerId)
        }
        let idsToSubscribe = self.channelIds.filter { resubscribe || self.channels[$0] == nil }
        if self.configuredChannelIds != nil {
            self.waitingForSnapshots.formUnion(idsToSubscribe)
        }
        for peerId in idsToSubscribe {
            let isNew = self.channels[peerId] == nil
            let channel = self.channels[peerId] ?? LocalFeedChannel()
            self.channels[peerId] = channel
            channel.disposable.set((self.channelPosts(peerId: peerId, count: self.postsPerChannel)
            |> deliverOn(self.queue)).start(next: { [weak self, weak channel] snapshot in
                guard let self, let channel, self.channels[peerId] === channel else {
                    return
                }
                channel.posts = snapshot.posts
                channel.isExhausted = snapshot.isExhausted
                channel.hasEarlierCachedMessages = snapshot.hasEarlierCachedMessages
                if self.waitingForSnapshots.remove(peerId) != nil {
                    if isNew, snapshot.hasLatestHole || (snapshot.posts.isEmpty && !snapshot.hasEarlierCachedMessages) {
                        self.enqueueHistory(peerId: peerId, request: Self.latestRequest)
                    } else if let hole = snapshot.windowHole {
                        self.enqueueHistory(peerId: peerId, request: HistoryRequest(upperId: hole.upperBound, lowerId: hole.lowerBound, count: localFeedPostsPerChannelStep))
                    }
                    self.pumpHistory()
                }
                self.postsUpdated()
            }))
        }
        if self.configuredChannelIds != nil {
            self.pumpHistory()
        }
        self.postsUpdated()
    }

    /// The configured feed reads across holes so its cached posts remain visible without a connection.
    /// Postbox's unclipped view hides its hole flags for populated histories, so inspect the hole index
    /// when opening or growing the window. Those views do not automatically trigger network fills.
    private func channelPosts(peerId: PeerId, count: Int) -> Signal<LocalFeedSnapshot, NoError> {
        let shouldTrackHoles = self.configuredChannelIds == nil
        let postbox = self.account.postbox
        return postbox.aroundMessageHistoryViewForLocation(.peer(peerId: peerId, threadId: nil), anchor: .upperBound, ignoreMessagesInTimestampRange: nil, ignoreMessageIds: Set(), count: count, trackHoles: shouldTrackHoles, clipHoles: shouldTrackHoles, fixedCombinedReadStates: nil, topTaggedMessageIdNamespaces: [Namespaces.Message.Cloud], tag: nil, appendMessagesFromTheSameGroup: !shouldTrackHoles, namespaces: .not(Namespaces.Message.allNonRegular), orderStatistics: [])
        |> mapToSignal { view, _, _ -> Signal<LocalFeedSnapshot, NoError> in
            var result: [FeedPageMessage] = []
            var oldestId: Int32?
            var newestId: Int32?
            var messageCount = 0
            for entry in view.entries {
                let message = entry.message
                guard message.id.namespace == Namespaces.Message.Cloud else {
                    continue
                }
                oldestId = min(oldestId ?? message.id.id, message.id.id)
                newestId = max(newestId ?? message.id.id, message.id.id)
                messageCount += 1
                // Service messages (a pinned post, a changed photo) are no posts; nor is an empty message.
                if message.media.contains(where: { $0 is TelegramMediaAction }) {
                    continue
                }
                if message.text.isEmpty && message.media.isEmpty {
                    continue
                }
                result.append(FeedPageMessage(id: message.id, timestamp: message.timestamp, groupingKey: message.groupingKey))
            }
            let hasEarlier = view.earlierId != nil
            if shouldTrackHoles {
                return .single(LocalFeedSnapshot(posts: result, isExhausted: !hasEarlier && !view.holeEarlier, hasEarlierCachedMessages: hasEarlier, hasLatestHole: false, windowHole: nil))
            }

            let posts = result
            let oldest = oldestId
            let newest = newestId
            let hasRoom = messageCount < count
            return postbox.transaction { transaction -> LocalFeedSnapshot in
                let holes = transaction.getHoles(peerId: peerId, namespace: Namespaces.Message.Cloud)
                let hasLatestHole = (holes.last ?? 0) > Int(newest ?? 0)
                let windowLowerBound = hasRoom ? 1 : Int(oldest ?? 1)
                let windowHole = holes.rangeView.last.flatMap { range -> ClosedRange<Int32>? in
                    guard range.upperBound > windowLowerBound else {
                        return nil
                    }
                    return Int32(range.lowerBound) ... Int32(range.upperBound - 1)
                }
                return LocalFeedSnapshot(posts: posts, isExhausted: !hasEarlier && holes.isEmpty, hasEarlierCachedMessages: hasEarlier, hasLatestHole: hasLatestHole, windowHole: windowHole)
            }
        }
    }

    private func enqueueHistory(peerId: PeerId, request: HistoryRequest) {
        if self.activeHistory[peerId] != request && self.pendingHistory[peerId] == nil {
            self.pendingHistory[peerId] = request
        }
    }

    /// Controlled feeds fill found holes directly, so opening a large subscription list doesn't start every
    /// channel's requests together. The standard history loader writes through Postbox and honors FloodWait.
    private func pumpHistory() {
        while self.allowsHistoryRequests, self.activeHistory.count < configuredFeedConcurrentRequests,
              let peerId = self.channelIds.first(where: { self.pendingHistory[$0] != nil && self.activeHistory[$0] == nil }),
              let job = self.pendingHistory.removeValue(forKey: peerId), let channel = self.channels[peerId] {
            self.activeHistory[peerId] = job
            let namespace = Namespaces.Message.Cloud
            let upper = MessageId(peerId: peerId, namespace: namespace, id: job.upperId)
            // Downward history ranges exclude their endpoint unless it is ID 1.
            let lowerId = job.lowerId == job.upperId ? job.lowerId : max(1, job.lowerId - 1)
            let lower = MessageId(peerId: peerId, namespace: namespace, id: lowerId)
            channel.request.set((fetchMessageHistoryHole(accountPeerId: self.account.peerId, source: .network(self.account.network), postbox: self.account.postbox, peerInput: .direct(peerId: peerId, threadId: nil), namespace: namespace, direction: .range(start: upper, end: lower), space: .everywhere, count: job.count, pendingReferences: self.account.viewTracker.pendingMessageReferences)
            |> deliverOn(self.queue)).start(completed: { [weak self, weak channel] in
                guard let self, let channel, self.channels[peerId] === channel else {
                    return
                }
                self.activeHistory.removeValue(forKey: peerId)
                self.pumpHistory()
                self.postsUpdated()
            }))
        }
        if self.isHistoryIdle || !self.allowsHistoryRequests {
            self.historyWaitTimer?.invalidate()
            self.historyWaitTimer = nil
            self.historyWaitExpired = false
            if self.state.isLoadingNewer || self.state.isLoadingOlder {
                self.state.isLoadingNewer = false
                self.state.isLoadingOlder = false
                self.pushState()
            }
        } else if !self.activeHistory.isEmpty && !self.historyWaitExpired && self.historyWaitTimer == nil {
            // Bound the visible wait, including on a cold, offline launch. Keep the existing requests:
            // MTProto can resume them on reconnect and retain a server-imposed FloodWait.
            let timer = SwiftSignalKit.Timer(timeout: 12.0, repeat: false, completion: { [weak self] in
                guard let self else { return }
                self.historyWaitTimer = nil
                self.historyWaitExpired = true
                self.state.isLoadingNewer = false
                self.state.isLoadingOlder = false
                self.pushState()
                self.postsUpdated()
            }, queue: self.queue)
            self.historyWaitTimer = timer
            timer.start()
        }
    }

    /// The first window goes out once every channel has answered; while channel histories keep arriving, later
    /// ones are merged a few times a second at most.
    private func postsUpdated() {
        if self.configuredChannelIds != nil && (!self.didDiscoverChannels || !self.waitingForSnapshots.isEmpty) {
            return
        }
        self.state.didLoadSnapshot = true
        if self.channels.values.contains(where: { $0.posts == nil }) {
            return
        }
        if self.state.isLoadingInitial || self.coalesceTimer == nil {
            self.mergePosts()
            self.coalesceTimer?.invalidate()
            let timer = SwiftSignalKit.Timer(timeout: localFeedCoalesceInterval, repeat: false, completion: { [weak self] in
                guard let self else {
                    return
                }
                self.coalesceTimer = nil
                if self.hasPendingPosts {
                    self.hasPendingPosts = false
                    self.postsUpdated()
                }
            }, queue: self.queue)
            self.coalesceTimer = timer
            timer.start()
        } else {
            self.hasPendingPosts = true
        }
    }

    /// News grows a contiguous timeline. The configured Feed merges each channel's recent window so a quiet
    /// channel is still visible alongside a busier one, including when its posts are only available offline.
    private func mergePosts() {
        self.mergeGeneration += 1
        let generation = self.mergeGeneration
        let lists = self.channels.values.map { ($0.posts ?? [], $0.isExhausted) }
        let usesFrontier = self.configuredChannelIds == nil
        self.workQueue.async { [weak self] in
            func position(_ message: FeedPageMessage) -> EngineFeedPosition {
                return EngineFeedPosition(date: message.timestamp, peerId: message.id.peerId, id: message.id.id)
            }
            var messages = lists.flatMap { $0.0 }
            if usesFrontier {
                let frontier = lists.compactMap { posts, exhausted in
                    return exhausted ? nil : posts.map(position).min()
                }.max()
                if let frontier {
                    messages = messages.filter { position($0) >= frontier }
                }
            }
            let newestFirst = messages.sorted(by: { position($0) > position($1) })
            let merged = groupFeedMessages(newestFirst).sorted(by: { $0.position > $1.position })
            self?.queue.async {
                guard let self, self.mergeGeneration == generation else {
                    return
                }
                self.merged = merged
                self.applyWindow()
            }
        }
    }

    private func applyWindow() {
        let entries = Array(self.merged.prefix(self.windowSize))
        let isFirstWindow = self.state.isLoadingInitial
        let hasNewRows = entries.count > self.state.entries.count
        let canGrowCachedViews = self.postsPerChannel < localFeedMaxPostsPerChannel && self.channels.values.contains(where: { $0.hasEarlierCachedMessages })
        self.state.entries = entries
        self.state.isLoadingInitial = self.configuredChannelIds != nil && entries.isEmpty && (canGrowCachedViews || (self.allowsHistoryRequests && !self.isHistoryIdle && !self.historyWaitExpired))
        if self.configuredChannelIds == nil {
            self.state.isLoadingOlder = false
            self.state.isLoadingNewer = false
        } else if hasNewRows || self.historyWaitExpired || self.waitingForSnapshots.isEmpty && canGrowCachedViews {
            // Cached pages remain scrollable while network fills are waiting for a connection.
            self.state.isLoadingOlder = false
        }
        self.state.hasError = self.historyWaitExpired && entries.isEmpty
        self.state.hasNewer = false
        self.state.hasOlder = self.merged.count > entries.count || (self.postsPerChannel < localFeedMaxPostsPerChannel && (self.configuredChannelIds == nil ? !entries.isEmpty : self.channels.values.contains(where: { !$0.isExhausted })))
        self.state.newestKnownPosition = entries.first?.position
        if isFirstWindow && !self.state.isLoadingInitial {
            self.state.windowGeneration += 1
            self.state.windowAnchor = .readMark
            self.state.windowReadMarkPosition = self.state.readMaxPosition
        }
        self.pushState()
        if self.configuredChannelIds != nil && entries.isEmpty && canGrowCachedViews && self.waitingForSnapshots.isEmpty {
            // A short window of service messages should not hide older cached posts.
            self.growChannelWindows()
        } else if self.wantsOlderWhenIdle && self.isHistoryIdle {
            self.wantsOlderWhenIdle = false
            self.loadOlder()
        }
    }

    func releaseRequests() {
        // Local history requests are controlled by allowsHistoryRequests.
    }

    func loadInitial() {
        if self.configuredChannelIds != nil {
            self.loadNewer(force: true)
            return
        }
        self.state.isLoadingInitial = true
        self.state.hasError = false
        self.pushState()
        self.postsPerChannel = localFeedInitialPostsPerChannel
        self.windowSize = localFeedWindowPage
        if self.hasReadState {
            self.updateChannelSubscriptions(resubscribe: true)
        }
    }

    /// The window is live: a pull only shows its refresh and ends.
    func loadNewer(force: Bool) {
        if self.configuredChannelIds != nil {
            guard force, !self.state.isLoadingNewer, !self.state.isLoadingOlder else {
                return
            }
            let waitingForPreviousBatch = self.historyWaitExpired && !self.isHistoryIdle
            self.historyWaitExpired = false
            self.state.isLoadingNewer = true
            self.pushState()
            if !waitingForPreviousBatch {
                for peerId in self.channelIds {
                    self.enqueueHistory(peerId: peerId, request: Self.latestRequest)
                }
            }
            self.pumpHistory()
            return
        }
        guard !self.state.isLoadingInitial, !self.state.isLoadingNewer else {
            return
        }
        self.state.isLoadingNewer = true
        self.pushState()
        self.queue.after(0.35, { [weak self] in
            guard let self, self.state.isLoadingNewer else {
                return
            }
            self.state.isLoadingNewer = false
            self.pushState()
        })
    }

    func loadOlder() {
        guard !self.state.isLoadingInitial, !self.state.isLoadingOlder, self.state.hasOlder else {
            return
        }
        if self.configuredChannelIds != nil {
            guard self.waitingForSnapshots.isEmpty else {
                self.wantsOlderWhenIdle = true
                return
            }
            if !self.isHistoryIdle && !self.channels.values.contains(where: { $0.hasEarlierCachedMessages }) {
                if self.merged.count > self.windowSize {
                    self.windowSize += localFeedWindowPage
                    self.applyWindow()
                } else {
                    self.wantsOlderWhenIdle = true
                }
                return
            }
        }
        self.windowSize += localFeedWindowPage
        if self.merged.count >= self.windowSize || self.postsPerChannel >= localFeedMaxPostsPerChannel {
            // Enough is merged already, or the channels are exhausted: just widen the window.
            if self.configuredChannelIds == nil {
                self.state.isLoadingOlder = true
                self.pushState()
            }
            self.applyWindow()
        } else {
            self.growChannelWindows()
        }
    }

    private func growChannelWindows() {
        self.postsPerChannel = min(localFeedMaxPostsPerChannel, self.postsPerChannel + localFeedPostsPerChannelStep)
        self.state.isLoadingOlder = true
        self.pushState()
        self.updateChannelSubscriptions(resubscribe: true)
    }

    func jumpToNewest(completion: @escaping (Bool) -> Void) {
        self.state.windowGeneration += 1
        self.state.windowAnchor = .top
        self.state.windowReadMarkPosition = nil
        self.state.hasNewer = false
        self.pushState()
        completion(true)
    }

    func revalidate() {
    }

    func markRead(upTo position: EngineFeedPosition) {
        guard let advanced = advancedFeedReadPosition(current: self.state.readMaxPosition, candidate: position) else {
            return
        }
        self.state.readMaxPosition = advanced
        self.pushState()
        self.pendingReadPosition = advanced
        if self.readTimer == nil {
            let timer = SwiftSignalKit.Timer(timeout: 0.5, repeat: false, completion: { [weak self] in
                guard let self else {
                    return
                }
                self.readTimer = nil
                self.commitRead()
            }, queue: self.queue)
            self.readTimer = timer
            timer.start()
        }
    }

    func markAllRead() {
        if let position = self.state.newestKnownPosition ?? self.state.entries.first?.position {
            self.markRead(upTo: position)
        }
    }

    private func commitRead() {
        guard let position = self.pendingReadPosition else {
            return
        }
        self.pendingReadPosition = nil
        let filterId = self.readFilterId
        let write = self.account.postbox.transaction { transaction -> Void in
            applyFeedReadState(transaction: transaction, filterId: filterId, maxPosition: position)
        }
        if self.configuredChannelIds != nil {
            let _ = write.startStandalone()
        } else {
            self.readWriteDisposable.set(write.start())
        }
    }
}
