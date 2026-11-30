import Display
import TelegramPresentationData
import UIKit

final class IOChannelFeedTitleView: UIView, NavigationBarTitleView {
    var requestUpdate: ((ContainedViewLayoutTransition) -> Void)?
    private let blur = UIVisualEffectView()
    private let icon = UIImageView(image: UIImage(systemName: "newspaper.fill"))
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let badge = UILabel()
    private var theme: PresentationTheme?
    private var unread = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isAccessibilityElement = true
        self.accessibilityTraits = .header
        self.blur.clipsToBounds = true
        self.blur.layer.cornerCurve = .continuous
        self.addSubview(self.blur)
        for view in [self.icon, self.titleLabel, self.subtitleLabel, self.badge] {
            self.blur.contentView.addSubview(view)
        }
        self.icon.tintColor = .white
        self.icon.backgroundColor = .systemBlue
        self.icon.contentMode = .center
        self.icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        self.icon.clipsToBounds = true
        self.titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        self.subtitleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        self.badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        self.badge.textAlignment = .center
        self.badge.clipsToBounds = true
        self.badge.layer.cornerRadius = 8
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(title: String, subtitle: String, unread: Int, theme: PresentationTheme) {
        guard self.titleLabel.text != title || self.subtitleLabel.text != subtitle || self.unread != unread || self.theme !== theme else { return }
        if self.theme !== theme {
            self.theme = theme
            self.blur.effect = UIBlurEffect(style: theme.overallDarkAppearance ? .systemMaterialDark : .systemMaterialLight)
            let nav = theme.rootController.navigationBar
            self.titleLabel.textColor = nav.primaryTextColor
            self.subtitleLabel.textColor = nav.secondaryTextColor
            self.badge.backgroundColor = nav.badgeBackgroundColor
            self.badge.textColor = nav.badgeTextColor
        }
        self.titleLabel.text = title
        self.subtitleLabel.text = subtitle
        self.unread = unread
        self.badge.text = unread > 99 ? "99+" : String(unread)
        self.accessibilityLabel = title
        self.accessibilityValue = unread > 0 ? "\(subtitle), \(unread)" : subtitle
        self.requestUpdate?(.immediate)
    }

    func animateLayoutTransition() {}

    func updateLayout(availableSize: CGSize, transition: ContainedViewLayoutTransition) -> CGSize {
        let height = max(0, min(40, availableSize.height))
        let badgeWidth = self.unread > 0 ? max(16, ceil(self.badge.intrinsicContentSize.width) + 8) : 0
        let textWidth = max(ceil(self.titleLabel.intrinsicContentSize.width), ceil(self.subtitleLabel.intrinsicContentSize.width))
        let width = max(0, min(availableSize.width, max(116, 51 + textWidth + (badgeWidth > 0 ? badgeWidth + 6 : 0))))
        let iconSize = max(0, min(32, min(height - 8, width - 8)))
        let textX = iconSize + 11
        let showsBadge = badgeWidth > 0 && width >= 112
        let availableTextWidth = max(0, width - textX - 8 - (showsBadge ? badgeWidth + 6 : 0))
        transition.updateFrame(view: self.blur, frame: CGRect(x: 0, y: 0, width: width, height: height))
        self.blur.layer.cornerRadius = height / 2
        self.icon.frame = CGRect(x: 4, y: (height - iconSize) / 2, width: iconSize, height: iconSize)
        self.icon.layer.cornerRadius = iconSize / 2
        self.titleLabel.frame = CGRect(x: textX, y: (height - 30) / 2, width: availableTextWidth, height: 17)
        self.subtitleLabel.frame = CGRect(x: textX, y: (height - 30) / 2 + 17, width: availableTextWidth, height: 13)
        self.badge.isHidden = !showsBadge
        self.badge.frame = CGRect(x: width - badgeWidth - 8, y: (height - 16) / 2, width: badgeWidth, height: 16)
        return CGSize(width: width, height: height)
    }
}
