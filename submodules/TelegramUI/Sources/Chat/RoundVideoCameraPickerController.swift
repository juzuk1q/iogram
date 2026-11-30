import AsyncDisplayKit
import Camera
import Display
import AVFoundation
import UIKit

private func zoomLabel(_ level: CGFloat) -> String {
    let value = (Double(level) * 10.0).rounded() / 10.0
    if value.truncatingRemainder(dividingBy: 1.0) == 0.0 {
        return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
    return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
}

final class RoundVideoCameraPickerController: ViewController {
    private let popup: UIVisualEffectView
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let lenses = UIStackView()
    private let frontButton = UIButton(type: .system)
    private let rearButton = UIButton(type: .system)
    private let source: () -> CGRect?
    private let initialAnchor: CGRect
    private var position: Camera.Position
    private var closing = false
    private var lastLayout: ContainerViewLayout?
    var completion: (((Camera.Position, CGFloat)?) -> Void)?

    init(isDark: Bool, isRussian: Bool, position: Camera.Position, rearLevels: [CGFloat], initialAnchor: CGRect, source: @escaping () -> CGRect?) {
        self.popup = UIVisualEffectView(effect: UIBlurEffect(style: isDark ? .systemMaterialDark : .systemMaterialLight))
        self.position = position
        self.initialAnchor = initialAnchor
        self.source = source
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
        self.blocksBackgroundWhenInOverlay = true
        self.popup.layer.cornerRadius = 20
        self.popup.layer.cornerCurve = .continuous
        self.popup.clipsToBounds = true
        self.popup.accessibilityViewIsModal = true
        self.popup.overrideUserInterfaceStyle = isDark ? .dark : .light
        self.popup.contentView.addSubview(self.scrollView)
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.addSubview(self.stack)
        self.stack.axis = .vertical
        self.stack.spacing = 4
        self.lenses.axis = .horizontal
        self.lenses.distribution = .fillEqually
        self.lenses.spacing = 4
        let choices: [(UIButton, String, Camera.Position)] = [
            (self.rearButton, isRussian ? "Основная" : "Rear", .back),
            (self.frontButton, isRussian ? "Фронтальная" : "Front", .front)
        ]
        for (button, title, position) in choices {
            self.configure(button, title: title)
            self.stack.addArrangedSubview(button)
            button.addAction(UIAction(title: title) { [weak self] _ in
                guard let self else { return }
                if position == .front || rearLevels.isEmpty {
                    self.close(selection: (position, 1.0))
                } else {
                    self.position = .back
                    self.updateSelection()
                    if let layout = self.lastLayout {
                        self.containerLayoutUpdated(layout, transition: .animated(duration: 0.19, curve: .easeInOut))
                    }
                }
            }, for: .touchUpInside)
        }
        for level in rearLevels {
            let button = UIButton(type: .system)
            let number = zoomLabel(level)
            self.configure(button, title: number + "×")
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.65
            self.lenses.addArrangedSubview(button)
            button.addAction(UIAction { [weak self] _ in
                self?.close(selection: (.back, level))
            }, for: .touchUpInside)
        }
        self.stack.addArrangedSubview(self.lenses)
        self.updateSelection()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure(_ button: UIButton, title: String) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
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
        self.lenses.isHidden = self.position != .back || self.lenses.arrangedSubviews.isEmpty
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        let outside = UIControl()
        outside.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        outside.frame = self.displayNode.bounds
        outside.addAction(UIAction(title: "") { [weak self] _ in self?.close(selection: nil) }, for: .touchUpInside)
        self.displayNode.view.addSubview(outside)
        self.displayNode.view.addSubview(self.popup)
        self.displayNodeDidLoad()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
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

    private func close(selection: (Camera.Position, CGFloat)?) {
        guard !self.closing else { return }
        self.closing = true
        UIView.animate(withDuration: 0.15, animations: {
            self.popup.alpha = 0
        }, completion: { _ in
            self.dismiss()
            self.completion?(selection)
            self.completion = nil
        })
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.lastLayout = layout
        let anchor = self.view.convert(self.source() ?? self.initialAnchor, from: self.view.window)
        let left = layout.safeInsets.left + 8
        let right = layout.size.width - layout.safeInsets.right - 8
        let top = max(layout.safeInsets.top, layout.statusBarHeight ?? 0) + 8
        let bottom = layout.size.height - layout.insets(options: .input).bottom - 8
        let width = max(1, min(224, right - left))
        let contentWidth = max(1, width - 16)
        let content = self.stack.systemLayoutSizeFitting(
            CGSize(width: contentWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let availableBottom = max(top, bottom)
        let proposedBottom = min(availableBottom, anchor.minY - 6)
        let desiredHeight = content.height + 16
        let popupBottom = proposedBottom - top >= min(88, desiredHeight) ? proposedBottom : availableBottom
        let height = min(desiredHeight, max(0, popupBottom - top))
        let x = max(left, min(right - width, anchor.midX - width / 2))
        transition.updateFrame(view: self.popup, frame: CGRect(x: x, y: popupBottom - height, width: width, height: height))
        self.scrollView.frame = CGRect(x: 0, y: 0, width: width, height: height)
        self.stack.frame = CGRect(x: 8, y: 8, width: contentWidth, height: content.height)
        self.scrollView.contentSize = CGSize(width: width, height: desiredHeight)
        self.scrollView.isScrollEnabled = height < desiredHeight
    }
}
