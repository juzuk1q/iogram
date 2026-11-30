import AccountContext
import AsyncDisplayKit
import CoreList
import CoreListComponentHost
import CounterControllerTitleView
import Display
import Foundation
import NewsFeedComponents
import NewsFeedSupport
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import UIKit

/// A feed of subscribed channels backed by the account's local histories.
public final class IOChannelFeedScreen: ViewController {
    private let context: AccountContext
    private let feedTitleView: CounterControllerTitleView
    private var presentation: PresentationData
    private lazy var list = NewsFeedListView()
    private let tabsScrollView = UIScrollView()
    private let tabs = UIStackView()
    private let pullIndicator = UIImageView(image: UIImage(systemName: "arrow.down"))
    private let refreshIndicator = UIActivityIndicatorView(style: .medium)
    private let observation = MetaDisposable()
    private let feedObservation = MetaDisposable()
    private let wantsMessageRows = ValuePromise(false, ignoreRepeated: true)
    private let allowsHistoryRequests = ValuePromise(false, ignoreRepeated: true)
    private var selectedIds = ValuePromise<[EnginePeer.Id]>(ignoreRepeated: true)
    private var presentationObservation: Disposable?
    private var accountPeerObservation: Disposable?
    private var feed: AddedFeedContext?
    private var feedState: AddedFeedContext.State?
    private var settings = IOChannelFeedSettings()
    private var channelCount = 0
    private var unreadCount = 0
    private var messages: [EngineMessage.Id: EngineMessage] = [:]
    private var accountPeer: EnginePeer?
    private var expandedPosts = Set<AnyHashable>()
    private var layout: ContainerViewLayout?
    private var pullArmed = false
    private var refreshGeneration = 0
    private var refreshVisible = false
    private var didSeeRefreshLoading = false
    private var visible = false
    private var lastPostCount = 0
    private var lastPostIdentity: AnyHashable?
    private var needsInitialBottomPosition = true
    private var skeleton: (CGFloat, NewsSkeletonModelRow)?

    private var isRussian: Bool { self.presentation.strings.baseLanguageCode == "ru" }
    private var feedTitle: String { self.isRussian ? "Лента" : "Feed" }

    private var preferences: Signal<IOChannelFeedSettings, NoError> {
        return ioChannelFeedSettings(accountManager: self.context.sharedContext.accountManager, accountId: self.context.account.id)
    }

    private lazy var channels = Promise(initializeOnFirstAccess: self.context.engine.feed.subscribedChannels())
    private lazy var settingsButton = UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain, target: self, action: #selector(self.openSettings))
    private lazy var readButton = UIBarButtonItem(image: UIImage(systemName: "checkmark.circle"), style: .plain, target: self, action: #selector(self.markAllRead))

    public init(context: AccountContext) {
        self.context = context
        let presentation = context.sharedContext.currentPresentationData.with { $0 }
        self.presentation = presentation
        self.feedTitleView = CounterControllerTitleView(theme: presentation.theme)
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentation))
        self.tabBarItem.image = UIImage(systemName: "newspaper")
        self.tabBarItem.selectedImage = UIImage(systemName: "newspaper.fill")
        self.scrollToTop = { [weak self] in
            guard let self, self.isNodeLoaded else { return }
            self.list.scrollToBottom()
        }
        self.statusBar.statusBarStyle = self.presentation.theme.rootController.statusBarStyle.style
        self.navigationItem.titleView = self.feedTitleView
        self.navigationItem.rightBarButtonItems = [self.settingsButton, self.readButton]
        self.updateNavigation()
        self.updateNavigationLabels()
        self.presentationObservation = (context.sharedContext.presentationData
        |> deliverOnMainQueue).start(next: { [weak self] presentation in
            guard let self else { return }
            self.presentation = presentation
            self.feedTitleView.theme = presentation.theme
            self.statusBar.statusBarStyle = presentation.theme.rootController.statusBarStyle.style
            self.setNavigationBarPresentationData(NavigationBarPresentationData(presentationData: presentation), animated: false)
            self.updateNavigation()
            self.updateNavigationLabels()
            if self.isNodeLoaded {
                self.skeleton = nil
                self.updateListTheme()
                self.updateTabs()
                self.updateRows()
            }
        })
        self.observeSettings()
    }

    required public init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.observation.dispose()
        self.feedObservation.dispose()
        self.presentationObservation?.dispose()
        self.accountPeerObservation?.dispose()
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.list.coreList.stacksFromBottom = true
        self.displayNode.view.addSubview(self.list)
        self.displayNode.view.addSubview(self.tabsScrollView)
        self.tabsScrollView.showsHorizontalScrollIndicator = false
        self.tabsScrollView.addSubview(self.tabs)
        self.tabs.axis = .horizontal
        self.tabs.spacing = 8
        self.displayNode.view.addSubview(self.pullIndicator)
        self.pullIndicator.contentMode = .center
        self.pullIndicator.alpha = 0
        self.pullIndicator.isAccessibilityElement = false
        self.displayNode.view.addSubview(self.refreshIndicator)
        self.refreshIndicator.hidesWhenStopped = true
        self.updateListTheme()
        self.updateTabs()

        self.list.onWillBeginDragging = { [weak self] in self?.pullArmed = false }
        self.list.onScrollOffsetChanged = { [weak self] _, _ in
            guard let self, self.list.isDragging, !self.refreshVisible, self.feed != nil else { return }
            let distance = self.list.pullDistance
            self.pullArmed = distance >= 54
            self.pullIndicator.center.y = self.list.insets.top + min(22, distance * 0.5)
            self.pullIndicator.alpha = max(0, min(1, (distance - 26) / 28))
        }
        self.list.onDidEndDragging = { [weak self] in
            guard let self else { return }
            self.pullIndicator.alpha = 0
            let shouldRefresh = self.pullArmed
            self.pullArmed = false
            if shouldRefresh {
                self.refresh()
            }
        }
        self.list.onEdgeReached = { [weak self] edge in
            if case .top = edge {
                self?.loadOlderIfNeeded()
            }
        }
        self.displayNodeDidLoad()
        self.wantsMessageRows.set(true)

        self.accountPeerObservation = (self.context.engine.data.subscribe(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId))
        |> deliverOnMainQueue).start(next: { [weak self] peer in
            self?.accountPeer = peer
            self?.updateRows()
        })

    }

    private func observeSettings() {
        self.observation.set((combineLatest(self.preferences, self.channels.get())
        |> deliverOnMainQueue).start(next: { [weak self] settings, channels in
            guard let self else { return }
            let category = settings.selectedCategory
            let previousCategory = self.settings.selectedCategory?.id
            let previousCategories = self.settings.categories
            self.settings = settings
            let ids = channels.filter { settings.includes($0) && (category?.channelIds.contains($0.peer.id) ?? true) }.map { $0.peer.id }
            self.channelCount = ids.count
            if self.feed == nil || category?.id != previousCategory {
                self.selectedIds = ValuePromise(ids, ignoreRepeated: true)
                self.bindFeed(categoryId: category?.id)
            } else {
                self.selectedIds.set(ids)
            }
            if self.isNodeLoaded && (settings.categories != previousCategories || category?.id != previousCategory) {
                self.updateTabs()
            }
            self.updateNavigation()
            self.updateRows()
        }))

    }

    private func updateListTheme() {
        self.displayNode.backgroundColor = self.presentation.theme.list.plainBackgroundColor
        self.list.reduceMotion = self.presentation.reduceMotion
        let accent = self.presentation.theme.list.itemAccentColor
        self.pullIndicator.tintColor = accent
        self.refreshIndicator.color = accent
    }

    private func bindFeed(categoryId: Int32?) {
        self.feedObservation.set(nil)
        self.feedState = nil
        self.messages = [:]
        self.expandedPosts = []
        self.lastPostCount = 0
        self.lastPostIdentity = nil
        self.needsInitialBottomPosition = true
        self.pullArmed = false
        self.unreadCount = 0
        if self.isNodeLoaded {
            self.pullIndicator.alpha = 0
            self.endRefresh()
        }
        let readFilterId = categoryId.map { -2 - $0 } ?? -2
        let feed = self.context.engine.feed.addedFeedContext(filterId: 0, source: .configuredChannels(ids: self.selectedIds.get(), readFilterId: readFilterId, allowsHistoryRequests: self.allowsHistoryRequests.get()))
        self.feed = feed
        let messageIds = feed.state |> map { $0.entries.flatMap(\.messageIds) }
        let engine = self.context.engine
        let rows = self.wantsMessageRows.get() |> mapToSignal { wanted -> Signal<NewsFeedMessages, NoError> in
            return wanted ? newsFeedMessages(engine: engine, ids: messageIds) : .single(NewsFeedMessages(ids: [], messages: [:]))
        }
        self.feedObservation.set((combineLatest(feed.state, rows)
        |> deliverOnMainQueue).start(next: { [weak self, weak feed] state, messages in
            guard let self, let feed, self.feed === feed else { return }
            self.unreadCount = state.localUnreadCount
            self.updateNavigation()
            guard self.isNodeLoaded else { return }
            let wasAtBottom = self.list.isAtBottomEdge
            if self.refreshVisible {
                self.didSeeRefreshLoading = self.didSeeRefreshLoading || state.isLoadingNewer
                if self.didSeeRefreshLoading && !state.isLoadingNewer {
                    self.endRefresh()
                }
            }
            // The combined signal can pair a newly grown window with the previous message query.
            // Keep the previous rows until the matching local query arrives.
            guard newsWindowIsResolved(entries: state.entries, loadedIds: messages.ids) else { return }
            self.feedState = state
            self.messages = messages.messages
            self.updateRows(wasAtBottom: wasAtBottom)
        }))
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.visible = true
        self.needsInitialBottomPosition = true
        self.updateRows()
        self.allowsHistoryRequests.set(true)
        if self.list.coreList.reachedLoadedEdges.contains(.top) {
            self.loadOlderIfNeeded()
        }
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.visible = false
        self.allowsHistoryRequests.set(false)
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.layout = layout
        self.updateRows()
    }

    private func updateNavigation() {
        let count = self.settings.showUnreadCounter ? self.unreadCount : 0
        let title = count == 0 ? self.feedTitle : "\(self.feedTitle) (\(count))"
        self.title = title
        self.feedTitleView.title = CounterControllerTitle(title: title, counter: self.feed == nil ? nil : self.presentation.strings.SharedMedia_SimilarChannelCount(Int32(clamping: self.channelCount)))
        self.tabBarItem.title = self.feedTitle
        self.tabBarItem.badgeValue = count == 0 ? nil : String(count)
    }

    private func updateNavigationLabels() {
        self.settingsButton.accessibilityLabel = self.isRussian ? "Настройки ленты" : "Feed Settings"
        self.readButton.accessibilityLabel = self.isRussian ? "Отметить всё прочитанным" : "Mark All as Read"
    }

    private func updateTabs() {
        for view in self.tabs.arrangedSubviews {
            self.tabs.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let tint = self.presentation.theme.list.itemAccentColor
        let categories = self.settings.categories.filter { !$0.isHidden }
        guard !categories.isEmpty else { return }
        let rows: [IOChannelFeedCategory?] = [nil] + categories.map { Optional($0) }
        for category in rows {
            let id = category?.id
            var configuration = UIButton.Configuration.plain()
            configuration.title = category.map { $0.emojiId == nil ? $0.displayTitle : $0.title } ?? (self.isRussian ? "Все" : "All")
            let iconInset = configuration.contentInsets.leading
            if category?.emojiId != nil { configuration.contentInsets.leading += 24 }
            configuration.baseForegroundColor = id == self.settings.selectedCategoryId ? tint : self.presentation.theme.list.itemSecondaryTextColor
            configuration.background.backgroundColor = id == self.settings.selectedCategoryId ? tint.withAlphaComponent(0.12) : .clear
            configuration.cornerStyle = .capsule
            let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                let _ = updateIOChannelFeedSettings(accountManager: self.context.sharedContext.accountManager, accountId: self.context.account.id, { $0.selectedCategoryId = id }).startStandalone()
            })
            if let emojiId = category?.emojiId {
                let icon = ioFeedCategoryIcon(emojiId, context: self.context, theme: self.presentation.theme)
                button.addSubview(icon)
                icon.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: iconInset),
                    icon.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                    icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20)
                ])
            }
            if id == self.settings.selectedCategoryId { button.accessibilityTraits.insert(.selected) }
            self.tabs.addArrangedSubview(button)
        }
    }

    private func updateRows(wasAtBottom: Bool? = nil) {
        guard let layout = self.layout else { return }
        let wasAtBottom = wasAtBottom ?? self.list.isAtBottomEdge
        let top = self.cleanNavigationHeight
        let tabHeight: CGFloat = self.tabs.arrangedSubviews.isEmpty ? 0 : 46
        let side = layout.safeInsets.left + (self.settings.widePosts ? 0.0 : 16.0)
        let insets = UIEdgeInsets(top: top + tabHeight, left: side, bottom: layout.insets(options: [.input]).bottom, right: layout.safeInsets.right + (self.settings.widePosts ? 0.0 : 16.0))
        self.list.frame = CGRect(origin: .zero, size: layout.size)
        self.tabsScrollView.frame = CGRect(x: 0, y: top, width: layout.size.width, height: tabHeight)
        self.tabsScrollView.backgroundColor = self.presentation.theme.list.plainBackgroundColor
        let tabsSize = self.tabs.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        self.tabs.frame = CGRect(x: side + 8, y: 4, width: tabsSize.width, height: max(0, tabHeight - 8))
        self.tabsScrollView.contentSize = CGSize(width: tabsSize.width + (side + 8) * 2, height: tabHeight)
        self.refreshIndicator.center = CGPoint(x: layout.size.width / 2, y: insets.top + 22)
        self.pullIndicator.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        self.pullIndicator.center = self.refreshIndicator.center
        let width = max(1, layout.size.width - insets.left - insets.right)
        let skeleton: NewsSkeletonModelRow
        if let cached = self.skeleton, cached.0 == width {
            skeleton = cached.1
        } else {
            skeleton = newsFeedSkeletonRowLayout(context: self.context, theme: self.presentation.theme, strings: self.presentation.strings, dateTimeFormat: self.presentation.dateTimeFormat, nameDisplayOrder: self.presentation.nameDisplayOrder, width: width)
            self.skeleton = (width, skeleton)
        }
        let environment = NewsFeedItemEnvironment(
            context: self.context, presentationData: self.presentation, skeletonRowLayout: skeleton,
            rowLoading: self.list.rowLoading, openPost: { [weak self] peer, id in self?.openPost(peer: peer, id: id) },
            postSwipe: nil, feedback: nil, postContextMenu: nil, floatingAvatarsChanged: nil, displayMode: .expanded,
            rowModeOverrides: [], expandedContent: { [weak self] message, id in self?.expandedContent(message: message, id: id) },
            showsReactions: true
        )
        let entries = self.feedState?.entries ?? []
        var seen = Set<AnyHashable>()
        var items = entries.reversed().compactMap { entry -> CoreListComponentItem? in
            let identity = newsPostIdentity(entry)
            guard seen.insert(identity).inserted else { return nil }
            return newsPostItem(entry: entry, messages: self.messages, environment: environment)
        }
        let postCount = items.count
        let lastPostIdentity = items.last?.identity
        let hasNewBottomPost = lastPostIdentity != self.lastPostIdentity
        self.lastPostIdentity = lastPostIdentity
        let isLoading = postCount == 0 && (self.feedState?.isLoadingInitial ?? true)
        if !isLoading && items.isEmpty {
            let hint: String
            if self.channelCount == 0 {
                hint = self.isRussian ? "Выбери каналы в настройках ленты" : "Choose channels in Feed Settings"
            } else if self.feedState?.hasError == true {
                hint = self.isRussian ? "Не удалось загрузить посты" : "Couldn’t load posts"
            } else {
                hint = self.isRussian ? "Пока нет постов" : "No posts yet"
            }
            let action = self.channelCount == 0 ? (self.isRussian ? "Настройки" : "Settings") : (self.isRussian ? "Обновить" : "Refresh")
            items = [newsStatusItem(theme: self.presentation.theme, text: hint, actionTitle: action, action: { [weak self] in
                guard let self else { return }
                if self.channelCount == 0 {
                    self.openSettings()
                } else {
                    self.refresh()
                }
            })]
        }
        self.list.setShowsSkeleton(isLoading, revealCascades: false, theme: self.presentation.theme, rowLayout: skeleton)
        let scrollTo: CoreListScrollTarget?
        if postCount > 0 && (self.needsInitialBottomPosition || (wasAtBottom && hasNewBottomPost)) {
            let viewportHeight = layout.size.height - insets.top - insets.bottom
            scrollTo = CoreListScrollTarget(index: postCount - 1, resolve: { height, _ in
                return viewportHeight - height
            })
            self.needsInitialBottomPosition = false
        } else {
            scrollTo = nil
        }
        self.list.update(size: layout.size, insets: insets, items: items, scrollTo: scrollTo, anchorMode: .preserveVisibleContent, animatesInsertions: false, transition: .immediate)
        if postCount > self.lastPostCount {
            Queue.mainQueue().async { [weak self] in
                guard let self, self.list.coreList.reachedLoadedEdges.contains(.top) else { return }
                self.loadOlderIfNeeded()
            }
        }
        self.lastPostCount = postCount
    }

    private func loadOlderIfNeeded() {
        guard self.visible, let state = self.feedState, state.hasOlder, !state.isLoadingOlder,
              !state.isLoadingInitial, !state.isLoadingNewer else { return }
        self.feed?.loadOlder()
    }

    private func refresh() {
        guard let feed = self.feed, !self.refreshVisible else { return }
        self.refreshGeneration += 1
        let generation = self.refreshGeneration
        self.refreshVisible = true
        self.didSeeRefreshLoading = self.feedState?.isLoadingNewer == true
        self.refreshIndicator.startAnimating()
        self.list.setRefreshHold(44)
        feed.loadNewer(force: true)
        Queue.mainQueue().after(12, { [weak self] in
            guard let self, self.refreshGeneration == generation else { return }
            self.endRefresh()
        })
    }

    private func endRefresh() {
        self.refreshVisible = false
        self.didSeeRefreshLoading = false
        self.refreshIndicator.stopAnimating()
        self.list.setRefreshHold(0)
    }

    @objc private func markAllRead() {
        self.feed?.markAllRead()
    }

    @objc private func openSettings() {
        (self.navigationController as? NavigationController)?.pushViewController(IOChannelFeedSettingsScreen(context: self.context, channels: self.channels.get()))
    }

    private func openPost(peer: EnginePeer, id: EngineMessage.Id) {
        guard let navigation = self.navigationController as? NavigationController else { return }
        if let position = self.feedState?.entries.first(where: { $0.messageIds.contains(id) })?.position {
            self.feed?.markRead(upTo: position)
        }
        self.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigation, context: self.context, chatLocation: .peer(peer), subject: .message(id: .id(id), highlight: nil, timecode: nil, setupReply: false, cachedAnchor: true), showsUnreadChatsBackBadge: false))
    }

    private func openPost(id: EngineMessage.Id) {
        let _ = (self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: id.peerId))
        |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let peer else { return }
            self?.openPost(peer: peer, id: id)
        })
    }

    private func openPeer(_ peer: EnginePeer) {
        guard let navigation = self.navigationController as? NavigationController else { return }
        self.context.sharedContext.navigateToChatController(NavigateToChatControllerParams(navigationController: navigation, context: self.context, chatLocation: .peer(peer)))
    }

    private func expandedContent(message: EngineMessage, id: AnyHashable) -> NewsFeedPostExpandedContent {
        return NewsFeedPostExpandedContent(
            presentationData: self.presentation, accountPeer: self.accountPeer, isTextExpanded: self.expandedPosts.contains(id),
            toggleTextExpanded: { [weak self] in
                guard let self else { return }
                if !self.expandedPosts.insert(id).inserted { self.expandedPosts.remove(id) }
                self.updateRows()
            }, openUrl: { [weak self] url in
                self?.openUrl(url)
            }, openMedia: { [weak self] message, _, transition in
                return self?.openMedia(message, transition: transition) ?? false
            }, openPeer: { [weak self] peer in
                self?.openPeer(peer)
            }, openInstantPage: { [weak self] message in
                guard let self, let navigation = self.navigationController as? NavigationController,
                      let page = self.context.sharedContext.makeInstantPageController(context: self.context, message: message, sourcePeerType: nil) else { return }
                navigation.pushViewController(page)
            }, openMessage: { [weak self] id in self?.openPost(id: id) }
        )
    }

    private func openUrl(_ url: String) {
        let context = self.context
        let _ = (context.sharedContext.resolveUrl(context: context, peerId: nil, url: url, skipUrlAuth: true)
        |> deliverOnMainQueue).start(next: { [weak self] resolved in
            guard let self else { return }
            context.sharedContext.openResolvedUrl(resolved, context: context, urlContext: .generic, navigationController: self.navigationController as? NavigationController, forceExternal: false, forceUpdate: false, openPeer: { [weak self] peer, _ in
                self?.openPeer(peer)
            }, sendFile: nil, sendSticker: nil, sendEmoji: nil, requestMessageActionUrlAuth: nil, joinVoiceChat: nil, present: { [weak self] controller, arguments in
                self?.present(controller, in: .window(.root), with: arguments)
            }, dismissInput: {}, contentContext: nil, progress: nil, completion: nil)
        })
    }

    private func openMedia(_ message: EngineMessage, transition: NewsGalleryTransition?) -> Bool {
        guard let navigation = self.navigationController as? NavigationController else { return false }
        return self.context.sharedContext.openChatMessage(OpenChatMessageParams(context: self.context, chatLocation: .peer(id: message.id.peerId), chatFilterTag: nil, chatLocationContextHolder: nil, message: message._asMessage(), standalone: false, reverseMessageGalleryOrder: false, navigationController: navigation, dismissInput: {}, present: { [weak self] controller, arguments, _ in
            self?.present(controller, in: .window(.root), with: arguments)
        }, transitionNode: { _, _, _ in
            return transition.map { ($0.node, $0.bounds, $0.snapshot) }
        }, addToTransitionSurface: { [weak self] view in
            self?.view.addSubview(view)
        }, openUrl: { [weak self] url in
            self?.openUrl(url)
        }, openPeer: { [weak self] peer, _ in
            self?.openPeer(EnginePeer(peer))
        }, callPeer: { _, _ in }, openConferenceCall: { _ in }, enqueueMessage: { _ in }, sendSticker: nil, sendEmoji: nil, setupTemporaryHiddenMedia: { _, _, _ in }, chatAvatarHiddenMedia: { _, _ in }))
    }
}
