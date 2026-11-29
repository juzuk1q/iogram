import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import AccountContext
import EmojiTextAttachmentView
import AnimationCache
import MultiAnimationRenderer

public final class IOExteraBadgeSheetController: ViewController {
    private let context: AccountContext
    private let peerTitle: String
    private let badge: IOExteraBadgeResolved
    private let isSelf: Bool
    private var presentationData: PresentationData

    private let dimView = UIView()
    private let cardView = UIView()
    private let scrollView = UIScrollView()
    private let starsView = UIView()
    private let closeCircleButton = UIButton(type: .system)
    private let artworkDisposables = DisposableSet()
    private let badgeActivity = MetaDisposable()
    private var badgePreview: IOExteraBadgePreview?
    private var badgeDescriptionView: IOExteraBadgeDescriptionView?
    private var lastBadgeLayout: ContainerViewLayout?
    public var dismissed: (() -> Void)?
    private let badgePillView = UIView()
    private let badgePillGradient = CAGradientLayer()
    private let badgePillLabel = UILabel()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let sectionHeaderLabel = UILabel()
    private let perksCardView = UIView()
    private var perkRows: [(badge: UIView, icon: UIImageView, title: UILabel, desc: UILabel, separator: UIView)] = []
    private let actionButton = UIButton(type: .system)
    private var isDismissing = false

    public init(context: AccountContext, peerTitle: String, badge: IOExteraBadgeResolved, isSelf: Bool, presentationData: PresentationData) {
        self.context = context
        self.peerTitle = peerTitle
        self.badge = badge
        self.isSelf = isSelf
        self.presentationData = presentationData

        super.init(navigationBarPresentationData: nil)

        self.statusBar.statusBarStyle = .Ignore
        self.blocksBackgroundWhenInOverlay = true
    }

    required public init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.artworkDisposables.dispose()
        self.badgeActivity.dispose()
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = .clear
        self.displayNodeDidLoad()
    }

    override public func displayNodeDidLoad() {
        super.displayNodeDidLoad()

        let theme = self.presentationData.theme

        self.dimView.backgroundColor = UIColor(white: 0.0, alpha: 0.45)
        self.dimView.alpha = 0.0
        self.dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.dimTapped)))
        self.displayNode.view.addSubview(self.dimView)

        self.cardView.backgroundColor = theme.list.blocksBackgroundColor
        self.cardView.layer.cornerRadius = 22.0
        if #available(iOS 13.0, *) {
            self.cardView.layer.cornerCurve = .continuous
        }
        self.cardView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        self.cardView.clipsToBounds = true
        self.displayNode.view.addSubview(self.cardView)
        self.cardView.accessibilityViewIsModal = true
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.alwaysBounceVertical = false
        self.cardView.addSubview(self.scrollView)

        self.starsView.isUserInteractionEnabled = false
        self.starsView.clipsToBounds = true
        self.scrollView.addSubview(self.starsView)
        self.populateSparkles(color: theme.list.itemAccentColor)

        self.closeCircleButton.backgroundColor = theme.list.itemSecondaryTextColor.withAlphaComponent(0.16)
        self.closeCircleButton.layer.cornerRadius = 22.0
        self.closeCircleButton.accessibilityLabel = self.presentationData.strings.Common_Close
        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 13.0, weight: .bold)
            self.closeCircleButton.setImage(UIImage(systemName: "xmark", withConfiguration: cfg), for: .normal)
        } else {
            self.closeCircleButton.setTitle("×", for: .normal)
        }
        self.closeCircleButton.tintColor = theme.list.itemPrimaryTextColor.withAlphaComponent(0.85)
        self.closeCircleButton.addTarget(self, action: #selector(self.closePressed), for: .touchUpInside)
        self.cardView.addSubview(self.closeCircleButton)

        let isRussian = self.presentationData.strings.baseLanguageCode == "ru"
        let preview = IOExteraBadgePreview(
            kind: self.badge.kind, color: UIColor(rgb: self.badge.colorRGB), number: self.badge.number,
            frontLabel: self.badge.tooltipTitle + (isRussian ? ". Нажмите, чтобы перевернуть." : ". Tap to turn over."),
            backLabel: (isRussian ? "Обратная сторона. " : "Reverse side. ") + self.badge.tooltipTitle
        )
        self.badgePreview = preview
        self.scrollView.addSubview(preview)
        if self.badge.description != nil {
            let descriptionView = IOExteraBadgeDescriptionView(context: self.context, badge: self.badge, peerTitle: self.peerTitle)
            descriptionView.contentSizeChanged = { [weak self] in
                guard let self, let layout = self.lastBadgeLayout else { return }
                self.containerLayoutUpdated(layout, transition: .immediate)
            }
            self.badgeDescriptionView = descriptionView
            self.scrollView.addSubview(descriptionView)
        }
        if self.badge.kind == .standard {
            let id = self.badge.documentId
            self.artworkDisposables.add((self.context.engine.stickers.resolveInlineStickers(fileIds: [id])
            |> deliverOnMainQueue).start(next: { [weak self, weak preview] files in
                guard let self, let file = files[id] else { return }
                let fetch = animationCacheFetchFile(context: self.context, userLocation: .other, userContentType: .sticker, resource: .media(media: .standalone(media: file), resource: file.resource), type: AnimationCacheAnimationType(file: file), keyframeOnly: true, customColor: file.isCustomTemplateEmoji ? .white : nil)
                self.artworkDisposables.add(self.context.animationRenderer.loadFirstFrameAsImage(
                    cache: self.context.animationCache, itemId: file.resource.id.stringRepresentation,
                    size: CGSize(width: 256, height: 256), fetch: fetch, completion: { [weak preview] image in
                        if let image { preview?.setFrontArtwork(image) }
                    }
                ))
            }))
        }

        self.badgePillGradient.colors = [
            UIColor(rgb: 0x57B5FF).cgColor,
            UIColor(rgb: 0x827BFF).cgColor
        ]
        self.badgePillGradient.startPoint = CGPoint(x: 0.0, y: 0.5)
        self.badgePillGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        self.badgePillView.layer.insertSublayer(self.badgePillGradient, at: 0)
        self.badgePillView.layer.cornerRadius = 12.0
        self.badgePillView.clipsToBounds = true
        self.scrollView.addSubview(self.badgePillView)

        self.badgePillLabel.font = Font.semibold(13.0)
        self.badgePillLabel.textColor = .white
        self.badgePillLabel.textAlignment = .center
        self.badgePillLabel.text = self.badge.tooltipTitle
        self.badgePillLabel.adjustsFontSizeToFitWidth = true
        self.badgePillLabel.minimumScaleFactor = 0.7
        self.badgePillView.addSubview(self.badgePillLabel)
        self.badgePillView.isHidden = false

        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0
        if self.isSelf {
            self.titleLabel.font = Font.bold(22.0)
            self.titleLabel.textColor = theme.list.itemPrimaryTextColor
            self.titleLabel.text = "Your Perks"
        } else {
            let full = NSMutableAttributedString(
                string: self.peerTitle,
                attributes: [
                    .font: Font.bold(21.0),
                    .foregroundColor: theme.list.itemAccentColor
                ]
            )
            full.append(NSAttributedString(
                string: " supports exteraGram",
                attributes: [
                    .font: Font.bold(21.0),
                    .foregroundColor: theme.list.itemPrimaryTextColor
                ]
            ))
            self.titleLabel.attributedText = full
        }
        self.scrollView.addSubview(self.titleLabel)

        self.subtitleLabel.font = Font.regular(15.0)
        self.subtitleLabel.textColor = theme.list.itemSecondaryTextColor
        self.subtitleLabel.textAlignment = .center
        self.subtitleLabel.numberOfLines = 0
        if self.isSelf, let number = self.badge.number {
            self.subtitleLabel.text = "Badge #\(number) — supporters get exclusive access to these features."
        } else if self.isSelf {
            self.subtitleLabel.text = "Supporters get exclusive access to these features."
        } else {
            self.subtitleLabel.text = "Supporters get exclusive access to multiple additional features."
        }
        self.scrollView.addSubview(self.subtitleLabel)

        self.sectionHeaderLabel.font = Font.regular(13.0)
        self.sectionHeaderLabel.textColor = theme.list.sectionHeaderTextColor
        self.sectionHeaderLabel.text = "WHAT'S INCLUDED"
        self.scrollView.addSubview(self.sectionHeaderLabel)

        self.perksCardView.backgroundColor = theme.list.itemBlocksBackgroundColor
        self.perksCardView.layer.cornerRadius = 16.0
        if #available(iOS 13.0, *) {
            self.perksCardView.layer.cornerCurve = .continuous
        }
        self.perksCardView.clipsToBounds = true
        self.scrollView.addSubview(self.perksCardView)

        let perks: [(UIColor, String, String, String)] = [
            (UIColor(rgb: 0x007AFF), "checkmark.seal.fill", "Numbered Badge", "A badge with your number next to your name, visible to everyone on exteraGram."),
            (UIColor(rgb: 0xAF52DE), "headphones", "Now Playing", "Show the track you're playing on Last.fm or stats.fm in your profile."),
            (UIColor(rgb: 0xFF9500), "calendar", "Registration Dates", "More accurate account creation dates in profiles."),
            (UIColor(rgb: 0xFF2D55), "megaphone.fill", "Early Builds", "A private channel with test versions before they're released.")
        ]

        for (index, item) in perks.enumerated() {
            let (color, symbol, title, desc) = item
            let iconBg = UIView()
            iconBg.backgroundColor = color
            iconBg.layer.cornerRadius = 7.0
            if #available(iOS 13.0, *) {
                iconBg.layer.cornerCurve = .continuous
            }
            self.perksCardView.addSubview(iconBg)

            let iconView = UIImageView()
            if #available(iOS 13.0, *) {
                let config = UIImage.SymbolConfiguration(pointSize: 15.0, weight: .semibold)
                iconView.image = UIImage(systemName: symbol, withConfiguration: config)?.withRenderingMode(.alwaysTemplate)
            }
            iconView.tintColor = .white
            iconView.contentMode = .scaleAspectFit
            iconBg.addSubview(iconView)

            let titleLbl = UILabel()
            titleLbl.font = Font.semibold(15.0)
            titleLbl.textColor = theme.list.itemPrimaryTextColor
            titleLbl.text = title
            titleLbl.numberOfLines = 1
            self.perksCardView.addSubview(titleLbl)

            let descLbl = UILabel()
            descLbl.font = Font.regular(13.0)
            descLbl.textColor = theme.list.itemSecondaryTextColor
            descLbl.text = desc
            descLbl.numberOfLines = 0
            self.perksCardView.addSubview(descLbl)

            let sep = UIView()
            sep.backgroundColor = theme.list.itemBlocksSeparatorColor
            sep.isHidden = index == perks.count - 1
            self.perksCardView.addSubview(sep)

            self.perkRows.append((iconBg, iconView, titleLbl, descLbl, sep))
        }

        self.actionButton.backgroundColor = theme.list.itemCheckColors.fillColor
        self.actionButton.setTitleColor(theme.list.itemCheckColors.foregroundColor, for: .normal)
        self.actionButton.titleLabel?.font = Font.semibold(17.0)
        self.actionButton.setTitle("Got it", for: .normal)
        self.actionButton.layer.cornerRadius = 14.0
        if #available(iOS 13.0, *) {
            self.actionButton.layer.cornerCurve = .continuous
        }
        self.actionButton.addTarget(self, action: #selector(self.closePressed), for: .touchUpInside)
        self.scrollView.addSubview(self.actionButton)
    }

    private func populateSparkles(color: UIColor) {
        let positions: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (0.14, 0.22, 11.0, 0.32), (0.22, 0.44, 8.0, 0.24), (0.10, 0.68, 9.0, 0.22),
            (0.30, 0.16, 7.0, 0.26), (0.33, 0.72, 12.0, 0.28), (0.68, 0.18, 9.0, 0.28),
            (0.76, 0.38, 13.0, 0.34), (0.86, 0.26, 8.0, 0.24), (0.82, 0.64, 10.0, 0.26),
            (0.66, 0.74, 8.0, 0.22), (0.18, 0.84, 7.0, 0.20), (0.89, 0.82, 8.0, 0.20),
            (0.40, 0.28, 6.0, 0.20), (0.60, 0.26, 7.0, 0.22)
        ]
        for (rx, ry, size, alpha) in positions {
            let lbl = UILabel()
            lbl.text = "✦"
            lbl.font = UIFont.systemFont(ofSize: size)
            lbl.textColor = color.withAlphaComponent(alpha)
            lbl.tag = Int(rx * 1000) * 1000 + Int(ry * 1000)
            self.starsView.addSubview(lbl)
        }
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.badgeActivity.set((self.context.sharedContext.applicationBindings.applicationIsActive
        |> distinctUntilChanged |> deliverOnMainQueue).start(next: { [weak self] active in
            self?.badgePreview?.setVisible(active)
        }))
        self.animateIn()
    }

    override public func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.dismissed?()
        self.badgeActivity.set(nil)
        self.badgePreview?.setVisible(false)
    }

    @objc private func dimTapped() {
        self.animateOutAndDismiss()
    }

    @objc private func closePressed() {
        self.animateOutAndDismiss()
    }

    private func animateIn() {
        if UIAccessibility.isReduceMotionEnabled {
            self.dimView.alpha = 1.0
            self.cardView.transform = .identity
            return
        }
        let cardHeight = self.cardView.bounds.height
        self.cardView.transform = CGAffineTransform(translationX: 0.0, y: max(240.0, cardHeight))
        UIView.animate(withDuration: 0.28, delay: 0.0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0.0, options: [.allowUserInteraction]) {
            self.dimView.alpha = 1.0
            self.cardView.transform = .identity
        }
    }

    private func animateOutAndDismiss() {
        guard !self.isDismissing else { return }
        self.isDismissing = true
        self.badgeActivity.set(nil)
        self.badgePreview?.setVisible(false)
        if UIAccessibility.isReduceMotionEnabled {
            self.dismiss()
            return
        }
        let cardHeight = self.cardView.bounds.height
        UIView.animate(withDuration: 0.22, delay: 0.0, options: [.curveEaseIn]) {
            self.dimView.alpha = 0.0
            self.cardView.transform = CGAffineTransform(translationX: 0.0, y: max(240.0, cardHeight))
        } completion: { [weak self] _ in
            self?.dismiss()
        }
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.lastBadgeLayout = layout

        self.dimView.frame = CGRect(origin: .zero, size: layout.size)

        let sideInset: CGFloat = 16.0
        let maxCardWidth = min(layout.size.width, 460.0)
        let innerWidth = maxCardWidth - sideInset * 2.0

        self.closeCircleButton.frame = CGRect(x: 12.0, y: 12.0, width: 44.0, height: 44.0)

        let badgeSide = floor(maxCardWidth * 0.64)
        let starsHeight = badgeSide + 40.0
        self.starsView.frame = CGRect(x: 0.0, y: 0.0, width: maxCardWidth, height: starsHeight)
        for subview in self.starsView.subviews {
            let rx = CGFloat(subview.tag / 1000) / 1000.0
            let ry = CGFloat(subview.tag % 1000) / 1000.0
            subview.sizeToFit()
            subview.center = CGPoint(x: maxCardWidth * rx, y: starsHeight * ry)
        }

        var y: CGFloat = 24.0
        let badgeSize = CGSize(width: badgeSide, height: badgeSide)
        self.badgePreview?.frame = CGRect(x: floor((maxCardWidth - badgeSize.width) / 2.0), y: y, width: badgeSize.width, height: badgeSize.height)
        y += badgeSize.height + 10.0

        if let descriptionView = self.badgeDescriptionView {
            let descriptionSize = descriptionView.sizeThatFits(CGSize(width: innerWidth, height: .greatestFiniteMagnitude))
            descriptionView.frame = CGRect(x: sideInset, y: y, width: descriptionSize.width, height: descriptionSize.height)
            y += descriptionSize.height + 12.0
        }

        if !self.badgePillView.isHidden {
            let pillTextSize = self.badgePillLabel.sizeThatFits(CGSize(width: innerWidth, height: 30.0))
            let pillWidth = min(innerWidth, ceil(pillTextSize.width) + 22.0)
            let pillHeight: CGFloat = 24.0
            self.badgePillView.frame = CGRect(x: floor((maxCardWidth - pillWidth) / 2.0), y: y, width: pillWidth, height: pillHeight)
            self.badgePillGradient.frame = self.badgePillView.bounds
            self.badgePillLabel.frame = self.badgePillView.bounds
            y += pillHeight + 10.0
        }

        let titleSize = self.titleLabel.sizeThatFits(CGSize(width: innerWidth - 16.0, height: 120.0))
        self.titleLabel.frame = CGRect(x: sideInset + 8.0, y: y, width: innerWidth - 16.0, height: ceil(titleSize.height))
        y += ceil(titleSize.height) + 6.0

        let subSize = self.subtitleLabel.sizeThatFits(CGSize(width: innerWidth - 16.0, height: 80.0))
        self.subtitleLabel.frame = CGRect(x: sideInset + 8.0, y: y, width: innerWidth - 16.0, height: ceil(subSize.height))
        y += ceil(subSize.height) + 18.0

        self.sectionHeaderLabel.frame = CGRect(x: sideInset + 14.0, y: y, width: innerWidth - 14.0, height: 18.0)
        y += 22.0

        let rowLeftInset: CGFloat = 14.0
        let iconBoxSize: CGFloat = 30.0
        let textX = rowLeftInset + iconBoxSize + 14.0
        let textWidth = innerWidth - textX - 14.0
        var cardY: CGFloat = 0.0
        for row in self.perkRows {
            cardY += 11.0
            let tSize = row.title.sizeThatFits(CGSize(width: textWidth, height: 40.0))
            let dSize = row.desc.sizeThatFits(CGSize(width: textWidth, height: 120.0))
            let contentHeight = ceil(tSize.height) + 2.0 + ceil(dSize.height)
            row.badge.frame = CGRect(x: rowLeftInset, y: cardY + 2.0, width: iconBoxSize, height: iconBoxSize)
            row.icon.frame = CGRect(x: 4.0, y: 4.0, width: iconBoxSize - 8.0, height: iconBoxSize - 8.0)
            row.title.frame = CGRect(x: textX, y: cardY, width: textWidth, height: ceil(tSize.height))
            row.desc.frame = CGRect(x: textX, y: cardY + ceil(tSize.height) + 2.0, width: textWidth, height: ceil(dSize.height))
            cardY += max(iconBoxSize + 4.0, contentHeight) + 11.0
            row.separator.frame = CGRect(x: textX, y: cardY - 0.5, width: innerWidth - textX, height: 0.5)
        }
        self.perksCardView.frame = CGRect(x: sideInset, y: y, width: innerWidth, height: cardY)
        y += cardY + 16.0

        let buttonHeight: CGFloat = 48.0
        self.actionButton.frame = CGRect(x: sideInset, y: y, width: innerWidth, height: buttonHeight)
        y += buttonHeight + max(16.0, layout.intrinsicInsets.bottom + 12.0)

        let cardX = floor((layout.size.width - maxCardWidth) / 2.0)
        let maxHeight = max(0.0, layout.size.height - layout.safeInsets.top - 12.0)
        let cardHeight = min(maxHeight, y)
        self.cardView.frame = CGRect(x: cardX, y: layout.size.height - cardHeight, width: maxCardWidth, height: cardHeight)
        self.scrollView.frame = self.cardView.bounds
        self.scrollView.contentSize = CGSize(width: maxCardWidth, height: y)
        self.scrollView.isScrollEnabled = y > cardHeight
    }
}
