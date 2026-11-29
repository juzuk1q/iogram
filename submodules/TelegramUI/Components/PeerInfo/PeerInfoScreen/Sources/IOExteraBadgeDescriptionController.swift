import AccountContext
import AsyncDisplayKit
import ComponentFlow
import Display
import EmojiStatusComponent
import Foundation
import Markdown
import TelegramCore
import UIKit

/// The same description and icon are used by the transient banner and the numbered badge sheet.
final class IOExteraBadgeDescriptionView: UIView {
    private let context: AccountContext
    private let badge: IOExteraBadgeResolved
    private let peerTitle: String
    private let label = UILabel()
    private let icon = ComponentView<Empty>()
    var contentSizeChanged: (() -> Void)?

    init(context: AccountContext, badge: IOExteraBadgeResolved, peerTitle: String) {
        self.context = context
        self.badge = badge
        self.peerTitle = peerTitle
        super.init(frame: .zero)
        self.backgroundColor = UIColor(white: 0.07, alpha: 0.97)
        self.layer.cornerRadius = 14
        self.clipsToBounds = true
        self.label.numberOfLines = 0
        self.label.textColor = .white
        self.label.adjustsFontForContentSizeCategory = true
        self.addSubview(self.label)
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
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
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
        let iconSize = self.icon.update(
            transition: .immediate,
            component: AnyComponent(EmojiStatusComponent(
                context: self.context,
                animationCache: self.context.animationCache,
                animationRenderer: self.context.animationRenderer,
                content: .animation(content: .customEmoji(fileId: self.badge.documentId), size: CGSize(width: 32, height: 32), placeholderColor: UIColor.white.withAlphaComponent(0.3), themeColor: .white, loopMode: .count(1)),
                isVisibleForAnimations: true,
                action: nil
            )),
            environment: {},
            containerSize: CGSize(width: 32, height: 32)
        )
        if let iconView = self.icon.view {
            if iconView.superview == nil {
                iconView.isUserInteractionEnabled = false
                self.addSubview(iconView)
            }
            iconView.frame = CGRect(x: 12, y: min(18, floor((self.bounds.height - iconSize.height) / 2)), width: iconSize.width, height: iconSize.height)
        }
        self.label.frame = CGRect(x: 56, y: 12, width: max(1, self.bounds.width - 68), height: max(0, self.bounds.height - 24))
    }
}

private final class IOExteraBadgeBannerRootView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let result = super.hitTest(point, with: event)
        return result === self ? nil : result
    }
}

public final class IOExteraBadgeDescriptionController: ViewController {
    private let descriptionView: IOExteraBadgeDescriptionView
    private let scrollView = UIScrollView()
    private let timeout: TimeInterval
    private var dismissWorkItem: DispatchWorkItem?
    private var lastLayout: ContainerViewLayout?
    private var isDismissing = false
    public var dismissed: (() -> Void)?

    public init(context: AccountContext, badge: IOExteraBadgeResolved, peerTitle: String) {
        self.descriptionView = IOExteraBadgeDescriptionView(context: context, badge: badge, peerTitle: peerTitle)
        self.timeout = min(12, max(4, Double(badge.description?.count ?? 0) / 24))
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
        self.blocksBackgroundWhenInOverlay = false
        self.descriptionView.contentSizeChanged = { [weak self] in
            guard let self, let layout = self.lastLayout else { return }
            self.containerLayoutUpdated(layout, transition: .immediate)
        }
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
        self.displayNodeDidLoad()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let workItem = DispatchWorkItem { [weak self] in self?.close() }
        self.dismissWorkItem?.cancel()
        self.dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + self.timeout, execute: workItem)
        UIAccessibility.post(notification: .announcement, argument: self.descriptionView.accessibilityLabel)
    }

    @objc private func close() {
        guard !self.isDismissing else { return }
        self.isDismissing = true
        self.dismissWorkItem?.cancel()
        self.dismissed?()
        self.dismiss()
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.lastLayout = layout
        let width = max(1, min(440, layout.size.width - layout.safeInsets.left - layout.safeInsets.right - 32))
        let top = max(layout.statusBarHeight ?? 0, layout.safeInsets.top) + 12
        let contentSize = self.descriptionView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let availableHeight = max(1, layout.size.height - top - layout.insets(options: .input).bottom - 16)
        let height = min(contentSize.height, availableHeight)
        self.scrollView.frame = CGRect(x: floor((layout.size.width - width) / 2), y: top, width: width, height: height)
        self.descriptionView.frame = CGRect(origin: .zero, size: contentSize)
        self.scrollView.contentSize = contentSize
        self.scrollView.isScrollEnabled = contentSize.height > height
    }
}
