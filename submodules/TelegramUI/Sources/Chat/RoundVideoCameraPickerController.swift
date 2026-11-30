import AsyncDisplayKit
import Camera
import Display
import AVFoundation
import Foundation
import UIKit

final class RoundVideoCameraPickerController: ViewController {
    private let popup: UIVisualEffectView
    private let outside = UIControl()
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let frontButton = UIButton(type: .system)
    private let rearButton = UIButton(type: .system)
    private let source: () -> CGRect?
    private let initialAnchor: CGRect
    private let position: Camera.Position
    private var closing = false
    private var pendingClose = false
    private var pendingSelection: Camera.Position?
    var completion: ((Camera.Position?) -> Void)?

    init(isDark: Bool, isRussian: Bool, position: Camera.Position, initialAnchor: CGRect, source: @escaping () -> CGRect?) {
        self.popup = UIVisualEffectView(effect: UIBlurEffect(style: isDark ? .systemMaterialDark : .systemMaterialLight))
        self.position = position
        self.initialAnchor = initialAnchor
        self.source = source
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
        self.statusBar.view.isUserInteractionEnabled = false
        self.blocksBackgroundWhenInOverlay = true
        self.popup.layer.cornerRadius = 20
        self.popup.layer.cornerCurve = .continuous
        self.popup.clipsToBounds = true
        self.popup.accessibilityViewIsModal = true
        self.popup.overrideUserInterfaceStyle = isDark ? .dark : .light
        self.popup.contentView.addSubview(self.scrollView)
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.addSubview(self.stack)
        self.stack.axis = .horizontal
        self.stack.distribution = .fillEqually
        self.stack.spacing = 4
        let choices: [(UIButton, String, Camera.Position)] = [
            (self.rearButton, isRussian ? "Основная" : "Rear", .back),
            (self.frontButton, isRussian ? "Фронтальная" : "Front", .front)
        ]
        for (button, title, position) in choices {
            self.configure(button, title: title)
            self.stack.addArrangedSubview(button)
            button.addAction(UIAction(title: title) { [weak self] _ in
                self?.close(selection: position)
            }, for: .touchUpInside)
        }
        self.updateSelection()
        NotificationCenter.default.addObserver(self, selector: #selector(self.contentSizeCategoryChanged), name: UIContentSizeCategory.didChangeNotification, object: nil)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func contentSizeCategoryChanged() {
        let font = UIFont.preferredFont(forTextStyle: .body)
        self.rearButton.titleLabel?.font = font
        self.frontButton.titleLabel?.font = font
        self.requestLayout(transition: .immediate)
    }

    private func configure(_ button: UIButton, title: String) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.textAlignment = .center
        button.setTitleColor(.label, for: .normal)
        button.accessibilityLabel = title
        button.layer.cornerRadius = 12
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    private func updateSelection() {
        for (button, selected) in [(self.rearButton, self.position == .back), (self.frontButton, self.position == .front)] {
            button.backgroundColor = selected ? UIColor.label.withAlphaComponent(0.10) : .clear
            button.accessibilityTraits = selected ? [.button, .selected] : [.button]
        }
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.outside.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.outside.frame = self.displayNode.bounds
        self.outside.addAction(UIAction(title: "") { [weak self] _ in self?.close(selection: nil) }, for: .touchUpInside)
        self.displayNode.view.addSubview(self.outside)
        self.displayNode.view.addSubview(self.popup)
        self.displayNodeDidLoad()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if self.pendingClose {
            self.pendingClose = false
            self.animateClose(selection: self.pendingSelection)
            return
        }
        self.popup.alpha = 0
        self.popup.transform = UIAccessibility.isReduceMotionEnabled ? .identity : CGAffineTransform(translationX: 0, y: 6)
        UIView.animate(withDuration: 0.20) {
            self.popup.alpha = 1
            self.popup.transform = .identity
        }
        UIAccessibility.post(notification: .screenChanged, argument: self.position == .back ? self.rearButton : self.frontButton)
    }

    override func accessibilityPerformEscape() -> Bool {
        self.close(selection: nil)
        return true
    }

    func cancel() {
        self.close(selection: nil)
    }

    private func close(selection: Camera.Position?) {
        guard !self.closing else { return }
        self.closing = true
        if !self.isViewLoaded || self.view.window == nil {
            self.pendingClose = true
            self.pendingSelection = selection
            return
        }
        self.animateClose(selection: selection)
    }

    private func animateClose(selection: Camera.Position?) {
        UIView.animate(withDuration: 0.15, animations: {
            self.popup.alpha = 0
        }, completion: { _ in
            self.dismiss()
            self.completion?(selection)
            self.completion = nil
        })
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !self.closing {
            self.closing = true
            let completion = self.completion
            self.completion = nil
            completion?(nil)
        }
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.outside.frame = CGRect(origin: .zero, size: layout.size)
        let anchor = self.view.convert(self.source() ?? self.initialAnchor, from: self.view.window)
        let left = layout.safeInsets.left + 8
        let right = layout.size.width - layout.safeInsets.right - 8
        let top = max(layout.safeInsets.top, layout.statusBarHeight ?? 0) + 8
        let bottom = layout.size.height - layout.insets(options: .input).bottom - 8
        let rearWidth = self.rearButton.sizeThatFits(CGSize(width: layout.size.width, height: .greatestFiniteMagnitude)).width
        let frontWidth = self.frontButton.sizeThatFits(CGSize(width: layout.size.width, height: .greatestFiniteMagnitude)).width
        let desiredWidth = max(112.0, 2.0 * max(max(rearWidth, frontWidth), 44.0) + 36.0)
        let width = max(1.0, min(desiredWidth, right - left))
        let contentWidth = max(1, width - 16)
        let buttonWidth = max(1.0, (contentWidth - self.stack.spacing) / 2.0)
        let textWidth = max(1.0, buttonWidth - 12.0)
        let rearHeight = self.rearButton.titleLabel?.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height ?? 0.0
        let frontHeight = self.frontButton.titleLabel?.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height ?? 0.0
        let contentHeight = max(44.0, ceil(max(rearHeight, frontHeight)) + 20.0)
        let availableBottom = max(top, bottom)
        let proposedBottom = min(availableBottom, anchor.minY - 6)
        let desiredHeight = contentHeight + 16.0
        let popupBottom = max(top, proposedBottom)
        let height = min(desiredHeight, max(0, popupBottom - top))
        let x = max(left, min(right - width, anchor.midX - width / 2))
        transition.updateFrame(view: self.popup, frame: CGRect(x: x, y: popupBottom - height, width: width, height: height))
        self.scrollView.frame = CGRect(x: 0, y: 0, width: width, height: height)
        self.stack.frame = CGRect(x: 8, y: 8, width: contentWidth, height: contentHeight)
        self.scrollView.contentSize = CGSize(width: width, height: desiredHeight)
        self.scrollView.isScrollEnabled = height < desiredHeight
    }
}
