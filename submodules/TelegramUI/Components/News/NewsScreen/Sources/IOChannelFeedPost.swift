import AccountContext
import AsyncDisplayKit
import AvatarNode
import ChatControllerInteraction
import ChatMessageItem
import ChatMessageItemView
import ComponentFlow
import Display
import LocalizedPeerData
import NewsFeedComponents
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit

/// Hosts the same node as the source channel. Only the channel pill and side buttons belong to Feed.
struct IOChannelFeedPost: Component {
    let context: AccountContext
    let presentation: PresentationData
    let background: ASDisplayNode
    let accountPeer: EnginePeer?
    let availableReactions: AvailableReactions?
    let channel: EnginePeer
    let messages: [EngineMessage]
    let showsChannel: Bool
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let openPost: () -> Void
    let openChannel: (EnginePeer) -> Void
    let openReplies: (EngineMessage.Id) -> Void
    let openMenu: (EngineMessage) -> Void
    let openUrl: (String) -> Void
    let openMedia: (EngineMessage, ChatMessageItemView?) -> Bool
    let openInstantPage: (EngineMessage) -> Void
    let openMessage: (EngineMessage.Id) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        return lhs.context === rhs.context && lhs.channel == rhs.channel && lhs.messages == rhs.messages
            && lhs.presentation == rhs.presentation && lhs.accountPeer == rhs.accountPeer
            && lhs.availableReactions == rhs.availableReactions && lhs.showsChannel == rhs.showsChannel
            && lhs.isExpanded == rhs.isExpanded
    }

    final class View: UIView {
        private let container = ASDisplayNode()
        private var itemNode: ListViewItemNode?
        private var mediaLayoutIds: [[EngineMedia.Id?]] = []
        private var hiddenMediaGeneration: Int?
        private let channelButton = UIButton(type: .custom)
        private let avatar = AvatarNode(font: avatarPlaceholderFont(size: 10))
        private let channelName = UILabel()
        private let channelBadge = UIImageView()
        private let jumpButton = UIButton(type: .system)
        private let repliesButton = UIButton(type: .system)
        private let expandButton = UIButton(type: .system)
        private var component: IOChannelFeedPost?
        private var replyId: EngineMessage.Id?

        override init(frame: CGRect) {
            super.init(frame: frame)
            self.container.subnodeTransform = CATransform3DMakeRotation(.pi, 0, 0, 1)
            self.addSubview(self.container.view)
            self.addSubview(self.channelButton)
            self.channelButton.layer.cornerCurve = .continuous
            self.channelButton.addSubview(self.avatar.view)
            self.avatar.view.isUserInteractionEnabled = false
            self.channelButton.addSubview(self.channelName)
            self.channelName.font = UIFont.preferredFont(forTextStyle: .subheadline)
            self.channelName.adjustsFontForContentSizeCategory = true
            self.channelName.lineBreakMode = .byTruncatingTail
            self.channelButton.addSubview(self.channelBadge)
            self.channelBadge.contentMode = .scaleAspectFit
            self.channelButton.addTarget(self, action: #selector(self.channelPressed), for: .touchUpInside)
            for button in [self.jumpButton, self.repliesButton, self.expandButton] {
                self.addSubview(button)
                button.layer.cornerCurve = .continuous
            }
            self.jumpButton.setImage(UIImage(systemName: "arrow.right"), for: .normal)
            self.jumpButton.addTarget(self, action: #selector(self.postPressed), for: .touchUpInside)
            self.repliesButton.setImage(UIImage(systemName: "bubble.left"), for: .normal)
            self.repliesButton.addTarget(self, action: #selector(self.repliesPressed), for: .touchUpInside)
            self.expandButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .footnote)
            self.expandButton.titleLabel?.adjustsFontForContentSizeCategory = true
            self.expandButton.addTarget(self, action: #selector(self.expandPressed), for: .touchUpInside)
        }

        required init?(coder: NSCoder) {
            preconditionFailure()
        }

        @objc private func channelPressed() {
            if let component = self.component { component.openChannel(component.channel) }
        }
        @objc private func postPressed() { self.component?.openPost() }
        @objc private func repliesPressed() {
            if let replyId = self.replyId { self.component?.openReplies(replyId) }
        }
        @objc private func expandPressed() { self.component?.toggleExpanded() }

        func update(component: IOChannelFeedPost, width: CGFloat) -> CGSize {
            self.component = component
            self.hiddenMediaGeneration = nil
            let data = component.presentation
            let isRussian = data.strings.baseLanguageCode == "ru"
            let service = data.theme.rootController.navigationBar
            let fill = service.opaqueBackgroundColor.withAlphaComponent(0.94)
            let foreground = service.primaryTextColor
            let bubbleWidth = max(1, width - 46)
            let content: [EngineMessage]
            let canExpand: Bool
            if let clipped = newsFeedCollapsedChatPost(messages: component.messages, presentationData: data, width: max(1, bubbleWidth - 48)) {
                canExpand = true
                content = component.isExpanded ? component.messages : clipped
            } else {
                canExpand = false
                content = component.messages
            }

            let actions = ChatMessageFeedItemActions(
                openUrl: component.openUrl,
                openMessage: { [weak self] message in
                    // Open media with the original message, including the unabridged caption.
                    let original = component.messages.first(where: { $0.id == message.id }) ?? message
                    return component.openMedia(original, self?.itemNode as? ChatMessageItemView)
                },
                openPeer: component.openChannel,
                openInstantPage: component.openInstantPage, navigateToMessage: component.openMessage,
                chatStyle: .init(backgroundNode: component.background, availableReactions: component.availableReactions, tapPost: component.openPost, openReplies: component.openReplies, openMenu: component.openMenu)
            )
            let item = component.context.sharedContext.makeChatMessageFeedItem(context: component.context, messages: content, presentationData: data, accountPeer: component.accountPeer, actions: actions)
            let ids = content.map { message in message.engineMedia.map(\.id) }
            if self.mediaLayoutIds != ids {
                self.itemNode?.visibility = .none
                self.itemNode?.removeFromSupernode()
                self.itemNode = nil
                self.mediaLayoutIds = ids
            }
            let params = ListViewItemLayoutParams(width: bubbleWidth, leftInset: 0, rightInset: 0, availableHeight: 10000, isStandalone: true)
            let neighbors = ListViewItemNeighbors(previous: nil, next: nil)
            if let itemNode = self.itemNode {
                item.updateNode(async: { $0() }, node: { itemNode }, params: params, neighbors: neighbors, animation: .None, completion: { layout, apply in
                    itemNode.contentSize = layout.contentSize
                    itemNode.insets = layout.insets
                    itemNode.frame = CGRect(origin: .zero, size: layout.size)
                    apply(ListViewItemApply())
                })
            } else {
                item.nodeConfiguredForParams(async: { $0() }, params: params, synchronousLoads: false, neighbors: neighbors, completion: { node, apply in
                    apply().1(ListViewItemApply())
                    self.container.addSubnode(node)
                    self.itemNode = node
                })
            }

            let title = component.channel.displayTitle(strings: data.strings, displayOrder: data.nameDisplayOrder)
            self.channelButton.isHidden = !component.showsChannel
            let channelHeight = max(32, ceil(self.channelName.font.lineHeight) + 10)
            if component.showsChannel {
                self.channelName.text = title
                self.channelName.textColor = foreground
                self.channelBadge.image = UIImage(systemName: component.channel.isVerified ? "checkmark.seal.fill" : "star")
                self.channelBadge.tintColor = component.channel.isVerified ? service.accentTextColor : service.secondaryTextColor
                let titleWidth = min(max(0, width - 80), ceil(self.channelName.intrinsicContentSize.width))
                self.channelButton.frame = CGRect(x: 4, y: 6, width: titleWidth + 65, height: channelHeight)
                self.channelButton.layer.cornerRadius = channelHeight / 2
                self.channelButton.backgroundColor = fill
                self.channelButton.accessibilityLabel = title
                self.avatar.setPeerV2(context: component.context, theme: data.theme, peer: component.channel, displayDimensions: CGSize(width: 24, height: 24))
                self.avatar.frame = CGRect(x: 5, y: (channelHeight - 24) / 2, width: 24, height: 24)
                self.channelName.frame = CGRect(x: 35, y: 0, width: titleWidth, height: channelHeight)
                self.channelBadge.frame = CGRect(x: titleWidth + 41, y: (channelHeight - 16) / 2, width: 16, height: 16)
            }

            if let item = (self.itemNode as? ChatMessageItemView)?.item, hasCommentButton(item: item) {
                self.replyId = item.content.firstMessage.id
            } else {
                self.replyId = nil
            }
            let top: CGFloat = component.showsChannel ? channelHeight + 10 : 2
            let bubbleHeight = self.itemNode?.frame.height ?? 0
            let sideHeight: CGFloat = self.replyId == nil ? 34 : 72
            let bodyHeight = max(bubbleHeight, sideHeight)
            self.container.frame = CGRect(x: 0, y: top, width: bubbleWidth, height: bubbleHeight)
            self.repliesButton.isHidden = self.replyId == nil
            self.jumpButton.accessibilityLabel = isRussian ? "Перейти к посту в канале" : "Open post in channel"
            self.repliesButton.accessibilityLabel = isRussian ? "Комментарии" : "Comments"
            for button in [self.jumpButton, self.repliesButton] {
                button.backgroundColor = fill
                button.tintColor = foreground
                button.layer.cornerRadius = 17
            }
            self.jumpButton.frame = CGRect(x: width - 39, y: top + bodyHeight - sideHeight, width: 34, height: 34)
            self.repliesButton.frame = self.jumpButton.frame.offsetBy(dx: 0, dy: 38)
            self.expandButton.isHidden = !canExpand
            self.expandButton.backgroundColor = fill
            self.expandButton.tintColor = service.accentTextColor
            self.expandButton.setTitle(component.isExpanded ? (isRussian ? "Свернуть" : "Show less") : (isRussian ? "Показать ещё" : "Show more"), for: .normal)
            self.expandButton.layer.cornerRadius = 14
            let expandWidth = min(bubbleWidth, self.expandButton.intrinsicContentSize.width + 24)
            self.expandButton.frame = CGRect(x: 6, y: top + bodyHeight + 2, width: expandWidth, height: 28)
            return CGSize(width: width, height: top + bodyHeight + (canExpand ? 32 : 0) + 4)
        }

        func updateViewport(_ viewport: CGRect, in surface: UIView, isVisible: Bool) {
            guard let itemNode = self.itemNode else { return }
            let frame = self.container.view.convert(self.container.bounds, to: surface)
            let clipped = frame.intersection(viewport)
            if isVisible, !clipped.isEmpty {
                let local = surface.convert(clipped, to: itemNode.view)
                itemNode.visibility = .visible(clipped.height / max(1, frame.height), local)
                let inverted = CGRect(x: frame.minX, y: surface.bounds.height - frame.maxY, width: frame.width, height: frame.height)
                itemNode.updateAbsoluteRect(inverted, within: surface.bounds.size)
            } else {
                itemNode.visibility = .none
            }
        }

        func updateHiddenMedia(_ hidden: [EngineMessage.Id: [EngineRawMedia]], generation: Int) {
            guard generation != self.hiddenMediaGeneration, let node = self.itemNode as? ChatMessageItemView else { return }
            self.hiddenMediaGeneration = generation
            node.item?.controllerInteraction.hiddenMedia = hidden
            node.updateHiddenMedia()
        }
    }

    func makeView() -> View { return View(frame: .zero) }

    func update(view: View, availableSize: CGSize, state: EmptyComponentState, environment: Environment<Empty>, transition: ComponentTransition) -> CGSize {
        return view.update(component: self, width: availableSize.width)
    }
}
