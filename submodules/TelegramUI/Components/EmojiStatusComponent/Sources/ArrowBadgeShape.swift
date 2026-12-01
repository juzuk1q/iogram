import CoreGraphics
import UIKit

/// Shared silhouette in normalized coordinates, with the origin at the top left.
public enum ArrowBadgeShape {
    private static let upperWing = CGPoint(x: 0.06, y: 0.31)
    private static let tip = CGPoint(x: 0.96, y: 0.06)
    private static let lowerWing = CGPoint(x: 0.66, y: 0.96)
    private static let notch = CGPoint(x: 0.43, y: 0.60)

    public static func path(in rect: CGRect, cornerRadius: CGFloat = 0.085) -> UIBezierPath {
        let vertices = [self.upperWing, self.tip, self.lowerWing, self.notch]
        func trim(_ vertex: CGPoint, toward neighbor: CGPoint) -> CGPoint {
            let dx = neighbor.x - vertex.x
            let dy = neighbor.y - vertex.y
            let distance = (dx * dx + dy * dy).squareRoot()
            let fraction = min(0.5, max(0.0, cornerRadius) / distance)
            return CGPoint(x: vertex.x + dx * fraction, y: vertex.y + dy * fraction)
        }
        func position(_ p: CGPoint) -> CGPoint {
            return CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
        }

        let path = UIBezierPath()
        for index in vertices.indices {
            let vertex = vertices[index]
            let start = position(trim(vertex, toward: vertices[(index + vertices.count - 1) % vertices.count]))
            let end = position(trim(vertex, toward: vertices[(index + 1) % vertices.count]))
            if index == 0 {
                path.move(to: start)
            } else {
                path.addLine(to: start)
            }
            path.addQuadCurve(to: end, controlPoint: position(vertex))
        }
        path.close()
        return path
    }
}
