import CoreGraphics

/// Where things land when the camera frame is shown scaled to fit a view.
public enum PreviewGeometry {
    /// The rectangle the whole frame occupies inside a view, keeping its shape.
    public static func aspectFit(frameWidth: Int, frameHeight: Int, in viewSize: CGSize) -> CGRect {
        guard frameWidth > 0, frameHeight > 0, viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }
        let scale = min(viewSize.width / CGFloat(frameWidth), viewSize.height / CGFloat(frameHeight))
        let width = CGFloat(frameWidth) * scale
        let height = CGFloat(frameHeight) * scale
        return CGRect(x: (viewSize.width - width) / 2, y: (viewSize.height - height) / 2, width: width, height: height)
    }

    /// The crop rectangle in view coordinates.
    public static func viewRect(for crop: CropRect, frameWidth: Int, frameHeight: Int, in viewSize: CGSize) -> CGRect {
        let fit = aspectFit(frameWidth: frameWidth, frameHeight: frameHeight, in: viewSize)
        guard fit.width > 0 else { return .zero }
        let scale = fit.width / CGFloat(frameWidth)
        return CGRect(
            x: fit.minX + CGFloat(crop.x) * scale,
            y: fit.minY + CGFloat(crop.y) * scale,
            width: CGFloat(crop.width) * scale,
            height: CGFloat(crop.height) * scale
        )
    }

    /// The frame pixel under a point of the view, or nil if the point is outside the picture.
    public static func framePixel(at point: CGPoint, frameWidth: Int, frameHeight: Int, in viewSize: CGSize) -> (x: Int, y: Int)? {
        let fit = aspectFit(frameWidth: frameWidth, frameHeight: frameHeight, in: viewSize)
        guard fit.width > 0, fit.contains(point) else { return nil }
        let scale = fit.width / CGFloat(frameWidth)
        let x = min(frameWidth - 1, max(0, Int((point.x - fit.minX) / scale)))
        let y = min(frameHeight - 1, max(0, Int((point.y - fit.minY) / scale)))
        return (x, y)
    }
}
