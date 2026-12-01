import Foundation
import UIKit
import Display
import ComponentFlow
import AccountContext
import TelegramCore
import TelegramPresentationData
import SwiftSignalKit

public final class IOExteraBadgeControl: HighlightTrackingButton {
    private let contentView: ComponentHostView<Empty>
    private var emojiComponent: EmojiStatusComponent?
    private var currentContext: AccountContext?
    public private(set) var currentBadge: IOExteraBadgeResolved?

    public var hitTestSlop = UIEdgeInsets(top: -6.0, left: -2.0, bottom: -6.0, right: -6.0)

    public override init(frame: CGRect = .zero) {
        self.contentView = ComponentHostView<Empty>()
        self.contentView.isUserInteractionEnabled = false

        super.init(frame: frame)

        self.isAccessibilityElement = false
        self.isExclusiveTouch = true
        self.addSubview(self.contentView)

        self.highligthedChanged = { [weak self] highlighted in
            guard let self, self.isUserInteractionEnabled else {
                return
            }
            if highlighted {
                self.layer.removeAnimation(forKey: "opacity")
                self.alpha = 0.6
            } else {
                let currentAlpha = self.alpha
                self.alpha = 1.0
                self.layer.animateAlpha(from: currentAlpha, to: 1.0, duration: 0.2)
            }
        }

        self.addTarget(self, action: #selector(self.pressed), for: .touchUpInside)
    }

    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if !self.isUserInteractionEnabled || self.isHidden || self.alpha < 0.01 {
            return false
        }
        return self.bounds.inset(by: self.hitTestSlop).contains(point)
    }

    public func contains(_ point: CGPoint, from sourceView: UIView) -> Bool {
        if self.superview == nil || !self.isUserInteractionEnabled || self.isHidden || self.alpha < 0.01 {
            return false
        }
        return self.point(inside: sourceView.convert(point, to: self), with: nil)
    }

    @discardableResult
    public func update(
        context: AccountContext,
        badge: IOExteraBadgeResolved,
        placeholderColor: UIColor,
        themeColor: UIColor,
        pointSize: CGSize = CGSize(width: 32.0, height: 32.0),
        containerSize: CGSize = CGSize(width: 20.0, height: 20.0),
        isVisibleForAnimations: Bool = true,
        useSharedAnimation: Bool = true,
        isInteractive: Bool = true,
        transition: ComponentTransition = .immediate
    ) -> CGSize {
        self.currentContext = context
        self.currentBadge = badge
        self.isUserInteractionEnabled = isInteractive

        let emojiComponent = EmojiStatusComponent(
            context: context,
            animationCache: context.animationCache,
            animationRenderer: context.animationRenderer,
            content: .ioExteraBadge(
                badge,
                animationSize: pointSize,
                placeholderColor: placeholderColor,
                accent: themeColor,
                dark: context.sharedContext.currentPresentationData.with { $0.theme.overallDarkAppearance }
            ),
            isVisibleForAnimations: isVisibleForAnimations,
            useSharedAnimation: useSharedAnimation,
            action: nil,
            tag: isInteractive ? context : nil
        )
        self.emojiComponent = emojiComponent

        let size = self.contentView.update(
            transition: transition,
            component: AnyComponent(emojiComponent),
            environment: {},
            containerSize: containerSize
        )
        transition.setFrame(view: self.contentView, frame: CGRect(origin: .zero, size: size))
        return size
    }

    public func updateVisibility(_ isVisibleForAnimations: Bool) {
        guard let emojiComponent = self.emojiComponent else {
            return
        }
        let updatedComponent = emojiComponent.withVisibleForAnimations(isVisibleForAnimations)
        self.emojiComponent = updatedComponent
        let _ = self.contentView.update(
            transition: .immediate,
            component: AnyComponent(updatedComponent),
            environment: {},
            containerSize: self.contentView.bounds.size
        )
    }

    public func performAction() {
        guard self.isUserInteractionEnabled, let context = self.currentContext, let badge = self.currentBadge else {
            return
        }
        context.sharedContext.presentIOExteraBadge(context: context, badge: badge, sourceView: self)
    }

    public func reset() {
        self.currentContext = nil
        self.currentBadge = nil
        self.emojiComponent = nil
        self.isUserInteractionEnabled = false
    }

    @objc private func pressed() {
        self.performAction()
    }
}
