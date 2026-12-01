import AccountContext
import AsyncDisplayKit
import AvatarNode
import ComponentFlow
import Dispatch
import Display
import EmojiStatusComponent
import Foundation
import Markdown
import QuartzCore
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit
import UIKitRuntimeUtils

private final class IOExteraBadgeDescriptionView: UIView {
    private let context: AccountContext
    private let badge: IOExteraBadgeResolved
    private let peerTitle: String
    private let label = UILabel()
    private let icon = ComponentView<Empty>()
    private let avatar: AvatarNode?
    private static let iconSize = CGSize(width: 32.0, height: 32.0)
    var contentSizeChanged: (() -> Void)?

    init(context: AccountContext, badge: IOExteraBadgeResolved, peerTitle: String, peer: EnginePeer?) {
        self.context = context
        self.badge = badge
        self.peerTitle = peerTitle
        self.avatar = badge.asset == nil ? AvatarNode(font: avatarPlaceholderFont(size: 13.0)) : nil
        super.init(frame: .zero)
        self.backgroundColor = UIColor(white: 0.07, alpha: 0.97)
        self.layer.cornerRadius = 14
        self.clipsToBounds = true
        self.label.numberOfLines = 0
        self.label.textColor = .white
        self.label.adjustsFontForContentSizeCategory = true
        self.addSubview(self.label)
        if let avatar = self.avatar {
            let theme = context.sharedContext.currentPresentationData.with { $0.theme }
            avatar.setPeer(context: context, theme: theme, peer: peer, displayDimensions: Self.iconSize)
            avatar.view.isUserInteractionEnabled = false
            avatar.view.isAccessibilityElement = false
            self.addSubview(avatar.view)
        }
        self.isAccessibilityElement = true
        self.updateFonts()
        NotificationCenter.default.addObserver(self, selector: #selector(self.updateFonts), name: UIContentSizeCategory.didChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateFonts() {
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: self.traitCollection)
        let boldFont = UIFont.systemFont(ofSize: font.pointSize, weight: .bold)
        let attributes = MarkdownAttributes(
            body: MarkdownAttributeSet(font: font, textColor: .white),
            bold: MarkdownAttributeSet(font: boldFont, textColor: .white),
            link: MarkdownAttributeSet(font: font, textColor: .white),
            linkAttribute: { _ in nil }
        )
        let text = NSMutableAttributedString(attributedString: parseMarkdownIntoAttributedString(self.badge.description ?? "", attributes: attributes))
        let titleRange = (text.string as NSString).range(of: self.peerTitle, options: .caseInsensitive)
        if !self.peerTitle.isEmpty, titleRange.location != NSNotFound {
            text.addAttribute(.font, value: boldFont, range: titleRange)
        } else if !self.peerTitle.isEmpty {
            text.insert(NSAttributedString(string: self.peerTitle + "\n", attributes: [.font: boldFont, .foregroundColor: UIColor.white]), at: 0)
        }
        self.label.attributedText = text
        self.accessibilityLabel = text.string
        self.setNeedsLayout()
        self.contentSizeChanged?()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let textWidth = max(1, size.width - 68)
        let textSize = self.label.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        return CGSize(width: size.width, height: max(56, ceil(textSize.height) + 24))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let slot = CGRect(x: 12.0, y: min(18.0, floor((self.bounds.height - Self.iconSize.height) / 2.0)), width: Self.iconSize.width, height: Self.iconSize.height)
        self.label.frame = CGRect(x: 56, y: 12, width: max(1, self.bounds.width - 68), height: max(0, self.bounds.height - 24))
        if let avatar = self.avatar {
            avatar.frame = slot
            return
        }
        let content: EmojiStatusComponent.Content
        switch self.badge.asset {
        case .rosette?, .arrow?:
            let scale = self.traitCollection.displayScale > 0.0 ? self.traitCollection.displayScale : UIScreenScale
            let appearance: IOArrowBadgeGlyph.Appearance = self.badge.kind == .rosetteOfficial ? .monochromeRosette : .arrow
            let image = IOArrowBadgeGlyph.preview(side: Self.iconSize.width, scale: scale, colorRGB: self.badge.colorRGB, dark: true, appearance: appearance)
            content = .image(image: image, tintColor: nil)
        case let .telegramDocument(documentId)?:
            content = .animation(content: .customEmoji(fileId: documentId), size: Self.iconSize, placeholderColor: UIColor.white.withAlphaComponent(0.3), themeColor: .white, loopMode: .count(1))
        case nil:
            return
        }
        let iconSize = self.icon.update(
            transition: .immediate,
            component: AnyComponent(EmojiStatusComponent(
                context: self.context,
                animationCache: self.context.animationCache,
                animationRenderer: self.context.animationRenderer,
                content: content,
                isVisibleForAnimations: true,
                action: nil
            )),
            environment: {},
            containerSize: Self.iconSize
        )
        if let iconView = self.icon.view {
            if iconView.superview == nil {
                iconView.isUserInteractionEnabled = false
                self.addSubview(iconView)
            }
            iconView.frame = CGRect(origin: slot.origin, size: iconSize)
        }
    }
}

private final class IOExteraBadgeBannerRootView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        return result === self ? nil : result
    }
}

public final class IOExteraBadgeDescriptionController: ViewController {
    private static let positionAnimationKey = "badgeBannerPosition"
    private let descriptionView: IOExteraBadgeDescriptionView
    private let scrollView = UIScrollView()
    private var dismissWorkItem: DispatchWorkItem?
    private var lastLayout: ContainerViewLayout?
    private var isDismissing = false
    public var dismissed: (() -> Void)?

    public init(context: AccountContext, badge: IOExteraBadgeResolved, peerTitle: String, peer: EnginePeer? = nil) {
        self.descriptionView = IOExteraBadgeDescriptionView(context: context, badge: badge, peerTitle: peerTitle, peer: peer)
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
        self.blocksBackgroundWhenInOverlay = false
        self.descriptionView.contentSizeChanged = { [weak self] in
            guard let self, let layout = self.lastLayout else { return }
            self.containerLayoutUpdated(layout, transition: .immediate)
        }
        let closeTitle = context.sharedContext.currentPresentationData.with { $0.strings.Common_Close }
        self.descriptionView.accessibilityCustomActions = [UIAccessibilityCustomAction(name: closeTitle, actionHandler: { [weak self] _ in
            guard let self else { return false }
            self.close()
            return true
        })]
    }

    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.dismissWorkItem?.cancel()
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode(viewBlock: { IOExteraBadgeBannerRootView() })
        self.displayNode.backgroundColor = .clear
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.indicatorStyle = .white
        self.scrollView.layer.cornerRadius = 14
        self.scrollView.clipsToBounds = true
        self.scrollView.addSubview(self.descriptionView)
        self.displayNode.view.addSubview(self.scrollView)
        self.scrollView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.close)))
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(self.close))
        swipe.direction = .up
        self.scrollView.addGestureRecognizer(swipe)
        self.scrollView.panGestureRecognizer.require(toFail: swipe)
        self.displayNodeDidLoad()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !self.ignoreAppearanceMethodInvocations(), self.dismissWorkItem == nil, !self.isDismissing else { return }
        self.scrollView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.20)
        if !UIAccessibility.isReduceMotionEnabled {
            self.animateOffset(from: -10.0, to: 0.0, duration: 0.20, removeOnCompletion: true)
        }
        let workItem = DispatchWorkItem { [weak self] in self?.close() }
        self.dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
        UIAccessibility.post(notification: .announcement, argument: self.descriptionView.accessibilityLabel)
    }

    @objc private func close() {
        guard !self.isDismissing else { return }
        self.isDismissing = true
        self.dismissWorkItem?.cancel()
        self.dismissWorkItem = nil
        self.scrollView.isUserInteractionEnabled = false
        let layer = self.scrollView.layer
        if !UIAccessibility.isReduceMotionEnabled {
            let offset = (layer.presentation()?.position.y ?? layer.position.y) - layer.position.y
            self.animateOffset(from: offset, to: -10.0, duration: 0.18, removeOnCompletion: false)
        }
        let opacity = CGFloat(layer.presentation()?.opacity ?? layer.opacity)
        layer.animateAlpha(from: opacity, to: 0.0, duration: 0.18, removeOnCompletion: false, completion: { [weak self] _ in
            guard let self else { return }
            self.presentingViewController?.dismiss(animated: false, completion: nil)
            self.dismissed?()
            self.dismissed = nil
        })
    }

    private func animateOffset(from: CGFloat, to: CGFloat, duration: Double, removeOnCompletion: Bool) {
        self.scrollView.layer.animateAdditive(
            from: NSValue(cgPoint: CGPoint(x: 0.0, y: from)),
            to: NSValue(cgPoint: CGPoint(x: 0.0, y: to)),
            keyPath: "position",
            key: Self.positionAnimationKey,
            timingFunction: CAMediaTimingFunctionName.easeInEaseOut.rawValue,
            duration: duration,
            removeOnCompletion: removeOnCompletion
        )
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.lastLayout = layout
        let availableWidth = max(1.0, layout.size.width - layout.safeInsets.left - layout.safeInsets.right)
        let width = max(1.0, min(440.0, availableWidth - 32.0))
        let top = max(layout.statusBarHeight ?? 0, layout.safeInsets.top) + 12
        let contentSize = self.descriptionView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let availableHeight = max(1, layout.size.height - top - layout.insets(options: .input).bottom - 16)
        let height = min(contentSize.height, availableHeight)
        self.scrollView.frame = CGRect(x: layout.safeInsets.left + floor((availableWidth - width) / 2), y: top, width: width, height: height)
        self.descriptionView.frame = CGRect(origin: .zero, size: contentSize)
        self.scrollView.contentSize = contentSize
        self.scrollView.isScrollEnabled = contentSize.height > height
    }
}
