import TelegramCore
import UIKit

public extension IOStickerShape {
    func containerStyle(theme: PresentationTheme, incoming: Bool, hasWallpaper: Bool, messageCornerRadius: CGFloat) -> (fill: UIColor?, cornerRadius: CGFloat) {
        switch self {
        case .default:
            return (nil, 0.0)
        case .rounded:
            return (theme.list.itemSecondaryTextColor.withAlphaComponent(0.18), 18.0)
        case .message:
            let colors = bubbleColorComponents(theme: theme, incoming: incoming, wallpaper: hasWallpaper)
            return (colors.fill.first ?? theme.list.itemBlocksBackgroundColor, messageCornerRadius)
        }
    }
}
