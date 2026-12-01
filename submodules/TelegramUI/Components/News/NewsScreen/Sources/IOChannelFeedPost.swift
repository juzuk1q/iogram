import AccountContext
import AsyncDisplayKit
import AvatarNode
import ChatControllerInteraction
import ChatMessageItem
import ChatMessageItemView
import ComponentFlow
import Display
import LocalizedPeerData
import QuartzCore
import TelegramCore
import TelegramPresentationData
import UIKit

/// Hosts the channel's message node with its source above the bubble.
struct IOChannelFeedPost: Component {
    let context: AccountContext
    let presentation: PresentationData
    let background: ASDisplayNode
    let accountPeer: EnginePeer?
    let availableReactions: AvailableReactions?
    let channel: EnginePeer
    let messages: [EngineMessage]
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
            && lhs.availableReactions == rhs.availableReactions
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
        private var component: IOChannelFeedPost?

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
        }

        required init?(coder: NSCoder) {
            preconditionFailure()
        }

        @objc private func channelPressed() {
            if let component = self.component { component.openChannel(component.channel) }
        }
        func update(component: IOChannelFeedPost, width: CGFloat) -> CGSize {
            self.component = component
            self.hiddenMediaGeneration = nil
            let data = component.presentation
            let service = data.theme.rootController.navigationBar

            let actions = ChatMessageFeedItemActions(
                openUrl: component.openUrl,
                openMessage: { [weak self] message in
                    return component.openMedia(message, self?.itemNode as? ChatMessageItemView)
                },
                openPeer: component.openChannel,
                openInstantPage: component.openInstantPage, navigateToMessage: component.openMessage,
                chatStyle: .init(backgroundNode: component.background, availableReactions: component.availableReactions, tapPost: component.openPost, openReplies: component.openReplies, openMenu: component.openMenu)
            )
            let item = component.context.sharedContext.makeChatMessageFeedItem(context: component.context, messages: component.messages, presentationData: data, accountPeer: component.accountPeer, actions: actions)
            let ids = component.messages.map { message in message.engineMedia.map(\.id) }
            if self.mediaLayoutIds != ids {
                self.itemNode?.visibility = .none
                self.itemNode?.removeFromSupernode()
                self.itemNode = nil
                self.mediaLayoutIds = ids
            }
            let params = ListViewItemLayoutParams(width: width, leftInset: 0, rightInset: 0, availableHeight: 10000, isStandalone: true)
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
            let channelHeight = max(30, ceil(self.channelName.font.lineHeight) + 8)
            self.channelName.text = title
            self.channelName.textColor = service.primaryTextColor
            self.channelBadge.image = UIImage(systemName: component.channel.isVerified ? "checkmark.seal.fill" : "star")
            self.channelBadge.tintColor = component.channel.isVerified ? service.accentTextColor : service.secondaryTextColor
            let titleWidth = min(max(0, width - 72), ceil(self.channelName.intrinsicContentSize.width))
            self.channelButton.frame = CGRect(x: 8, y: 6, width: titleWidth + 56, height: channelHeight)
            self.channelButton.layer.cornerRadius = channelHeight / 2
            self.channelButton.backgroundColor = service.opaqueBackgroundColor.withAlphaComponent(0.94)
            self.channelButton.accessibilityLabel = title
            self.avatar.setPeerV2(context: component.context, theme: data.theme, peer: component.channel, displayDimensions: CGSize(width: 20, height: 20))
            self.avatar.frame = CGRect(x: 5, y: (channelHeight - 20) / 2, width: 20, height: 20)
            self.channelName.frame = CGRect(x: 31, y: 0, width: titleWidth, height: channelHeight)
            self.channelBadge.frame = CGRect(x: titleWidth + 37, y: (channelHeight - 14) / 2, width: 14, height: 14)

            let top = channelHeight + 10
            let bubbleHeight = self.itemNode?.frame.height ?? 0
            self.container.frame = CGRect(x: 0, y: top, width: width, height: bubbleHeight)
            return CGSize(width: width, height: top + bubbleHeight + 4)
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
