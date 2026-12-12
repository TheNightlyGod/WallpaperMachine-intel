import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// Makes a small preview presentable where it is drawn several times its size. A Workshop
/// preview is often a 256 px GIF, dithered to 256 colours; stretched over a large card, the
/// dither shows as grain and each pixel as a block. A slight blur at the picture's own size
/// takes the grain out and a Lanczos scale replaces the blocks, so the picture reads as soft
/// instead of broken. It adds no detail: a wallpaper's still (`WallpaperStillStore`) is what
/// makes it sharp.
///
/// One instance holds one Core Image context; whoever makes it lets it go with the view it
/// serves, so nothing stays in memory afterwards.
final class PreviewSmoother: @unchecked Sendable {
    /// A picture is smoothed only when it is drawn at more than this many times its size.
    static let leastEnlargement = 2.0
    /// The most a picture is enlarged; beyond it the view's own scaling takes over.
    static let mostEnlargement = 8.0
    /// The blur that takes the dither out, in the picture's own pixels.
    static let blurRadius: Float = 0.6
    /// Pictures larger than this are left alone: they are not the small previews this is for.
    static let largestSource = 1024

    private let context = CIContext(options: [.cacheIntermediates: false])

    /// Whether a picture `pixels` on its long side wants smoothing when drawn `drawn` pixels long.
    static func wantsSmoothing(pixels: Int, drawn: Int) -> Bool {
        pixels > 0 && pixels <= largestSource && Double(drawn) > Double(pixels) * leastEnlargement
    }

    /// `image` enlarged towards `longSide` pixels on its long side, smoothed. Nil when it needs
    /// none (`wantsSmoothing`) or could not be drawn. Safe to call off the main thread.
    func smoothed(_ image: CGImage, longSide: Int) -> CGImage? {
        let pixels = max(image.width, image.height)
        guard Self.wantsSmoothing(pixels: pixels, drawn: longSide) else { return nil }
        let enlargement = min(Double(longSide) / Double(pixels), Self.mostEnlargement)
        let source = CIImage(cgImage: image)
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = source.clampedToExtent()
        blur.radius = Self.blurRadius
        let scale = CIFilter.lanczosScaleTransform()
        scale.inputImage = blur.outputImage?.cropped(to: source.extent)
        scale.scale = Float(enlargement)
        scale.aspectRatio = 1
        guard let output = scale.outputImage else { return nil }
        return context.createCGImage(output, from: output.extent.integral)
    }
}
