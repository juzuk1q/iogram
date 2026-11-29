import Foundation
import SwiftSignalKit
import Postbox

/// Whether this build talks the feed API (`TELEGRAM_NEWS_FEED_API`). Layer 233 as the server serves it has none: while
/// this is false nothing is sent, and the app hides News (`isNewsFeedEnabled`; `submodules/TelegramApi/CLAUDE.md`,
/// "Parked APIs").
#if TELEGRAM_NEWS_FEED_API
public let newsFeedApiIsAvailable = true
#else
public let newsFeedApiIsAvailable = false
#endif

public struct EngineFeedChannel: Equatable {
    public let peer: EnginePeer
    public let isArchived: Bool
}

public extension TelegramEngine {
    final class Feed {
        private let account: Account

        init(account: Account) {
            self.account = account
        }

        public func addedFeedContext(filterId: Int32, source: AddedFeedSource) -> AddedFeedContext {
            return AddedFeedContext(account: self.account, filterId: filterId, source: source)
        }

        public func subscribedChannels() -> Signal<[EngineFeedChannel], NoError> {
            let account = self.account
            func isSubscribedChannel(_ peer: Peer) -> Bool {
                guard let channel = peer as? TelegramChannel, case .broadcast = channel.info else {
                    return false
                }
                return channel.participationStatus == .member
            }
            func channels(groupId: PeerGroupId, archived: Bool, count: Int) -> Signal<[EngineFeedChannel], NoError> {
                return account.postbox.tailChatListView(groupId: groupId, filterPredicate: nil, count: count, summaryComponents: ChatListEntrySummaryComponents(), extractCachedData: nil, accountPeerId: account.peerId)
                |> mapToSignal { view, _ -> Signal<[EngineFeedChannel], NoError> in
                    if view.earlierIndex != nil {
                        return channels(groupId: groupId, archived: archived, count: count * 2)
                    }
                    // Rendering the chat list clips entries across holes. Keep subscribed channels from the
                    // whole stored list available while that dialog hole is open or the account is offline.
                    return account.postbox.transaction { transaction in
                        transaction.getChatListPeers(groupId: groupId, filterPredicate: nil, additionalFilter: isSubscribedChannel).map { peer in
                            return EngineFeedChannel(peer: EnginePeer(peer), isArchived: archived)
                        }
                    }
                }
            }
            return combineLatest(channels(groupId: .root, archived: false, count: 128), channels(groupId: Namespaces.PeerGroup.archive, archived: true, count: 128))
            |> map { main, archive in
                var seen = Set<EnginePeer.Id>()
                return (main + archive).filter { seen.insert($0.peer.id).inserted }
            }
            |> distinctUntilChanged
        }

        public func forYouFeedContext() -> ForYouFeedContext {
            return ForYouFeedContext(account: self.account)
        }

        public func interestCategories() -> Signal<EngineInterestCategories?, NoError> {
            return _internal_feedInterestCategories(account: self.account)
        }

        public func setInterestCategories(ids: [Int32]) -> Signal<Never, NoError> {
            return _internal_setFeedInterestCategories(account: self.account, ids: ids)
        }

        /// Server-side search over the For you feed (`feed.getForYou` with a query): one page of posts, nil on a
        /// network error.
        public func searchForYouPosts(query: String, limit: Int32) -> Signal<[EngineFeedEntry]?, NoError> {
            return _internal_searchForYouPosts(account: self.account, query: query, limit: limit)
        }

        /// `feed.likePost`. Completes when the server answered or the request failed.
        public func likePost(id: EngineMessage.Id) -> Signal<Never, NoError> {
            return _internal_voteFeedPost(account: self.account, id: id, like: true)
        }

        /// `feed.dislikePost`. Completes when the server answered or the request failed.
        public func dislikePost(id: EngineMessage.Id) -> Signal<Never, NoError> {
            return _internal_voteFeedPost(account: self.account, id: id, like: false)
        }
    }
}
