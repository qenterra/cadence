import AppKit
import ImageIO
import MediaPlayer

@MainActor
protocol SystemMediaArtworkProviding: AnyObject {
    func artwork(for id: UUID) async -> MPMediaItemArtwork?
}

struct SystemMediaArtworkImageSource: Sendable {
    private static let maximumDimension: CGFloat = 2048
    let data: Data
    let boundsSize: NSSize

    init?(data: Data) {
        guard let image = ArtworkImageLimits.properties(of: data) else { return nil }
        self.data = data
        let dpiWidth = Self.dotsPerInch(kCGImagePropertyDPIWidth, in: image.values)
        let dpiHeight = Self.dotsPerInch(kCGImagePropertyDPIHeight, in: image.values)
        boundsSize = Self.bounded(
            NSSize(width: CGFloat(image.width) * 72 / dpiWidth, height: CGFloat(image.height) * 72 / dpiHeight)
        )
    }

    func image(at requestedSize: NSSize) -> NSImage? {
        let outputSize = resolvedSize(for: requestedSize)
        let limit = Int(max(outputSize.width, outputSize.height).rounded(.up))
        guard let source = ArtworkImageLimits.decode(from: data, maximumPixelDimension: limit) else { return nil }
        guard outputSize != boundsSize else {
            return NSImage(cgImage: source, size: outputSize)
        }
        return resizedImage(
            source,
            requestedSize: outputSize
        )
    }

    private func resolvedSize(for requestedSize: NSSize) -> NSSize {
        guard requestedSize.width.isFinite, requestedSize.height.isFinite,
              requestedSize.width > 0, requestedSize.height > 0 else {
            return boundsSize
        }
        return Self.bounded(requestedSize)
    }

    private static func bounded(_ size: NSSize) -> NSSize {
        let scale = min(1, maximumDimension / max(size.width, size.height))
        return NSSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
    }

    private func resizedImage(
        _ source: CGImage,
        requestedSize: NSSize
    ) -> NSImage {
        let pixelWidth = max(Int(requestedSize.width.rounded(.up)), 1)
        let pixelHeight = max(Int(requestedSize.height.rounded(.up)), 1)
        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return NSImage(cgImage: source, size: requestedSize)
        }
        context.interpolationQuality = .high
        context.draw(
            source,
            in: CGRect(
                x: 0,
                y: 0,
                width: CGFloat(pixelWidth),
                height: CGFloat(pixelHeight)
            )
        )
        guard let output = context.makeImage() else {
            return NSImage(cgImage: source, size: requestedSize)
        }
        return NSImage(cgImage: output, size: requestedSize)
    }

    private static func dotsPerInch(_ key: CFString, in properties: [CFString: Any]) -> CGFloat {
        guard let value = properties[key] as? NSNumber, value.doubleValue.isFinite,
              value.doubleValue >= 1 else { return 72 }
        return CGFloat(value.doubleValue)
    }
}

private func makeSystemMediaArtwork(
    source: SystemMediaArtworkImageSource
) -> MPMediaItemArtwork {
    MPMediaItemArtwork(
        boundsSize: source.boundsSize
    ) { requestedSize in
        source.image(at: requestedSize)
            ?? NSImage(size: source.boundsSize)
    }
}

@MainActor
final class SystemMediaArtworkProvider: SystemMediaArtworkProviding {
    typealias AssetLoader = @MainActor (UUID) async -> ArtworkAsset?

    private let loadAsset: AssetLoader
    private let cache = NSCache<NSString, MPMediaItemArtwork>()

    init(loadAsset: @escaping AssetLoader) {
        self.loadAsset = loadAsset
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func artwork(for id: UUID) async -> MPMediaItemArtwork? {
        guard let asset = await loadAsset(id) else {
            return nil
        }
        let key = "\(id.uuidString)-\(asset.revision)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        guard let source = SystemMediaArtworkImageSource(data: asset.data) else {
            return nil
        }
        let artwork = makeSystemMediaArtwork(
            source: source
        )
        cache.setObject(artwork, forKey: key, cost: asset.data.count)
        return artwork
    }
}
