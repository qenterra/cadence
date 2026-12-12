import CoreGraphics
import Foundation
import ImageIO

actor RhythmArtworkPaletteCache {
    private struct Key: Hashable {
        let id: UUID
        let revision: Int
        let variant: ArtworkAssetVariant
    }

    private var palettes: [Key: RhythmAccentPalette] = [:]

    func palette(for asset: ArtworkAsset) async -> RhythmAccentPalette {
        let key = Key(
            id: asset.id,
            revision: asset.revision,
            variant: asset.variant
        )
        if let palette = palettes[key] {
            return palette
        }
        let data = asset.data
        let palette = await Task.detached(priority: .utility) {
            RhythmArtworkPaletteExtractor.extract(from: data)
                ?? .cadenceFallback
        }.value

        palettes[key] = palette
        return palette
    }
}

private enum RhythmArtworkPaletteExtractor {
    static func extract(from data: Data) -> RhythmAccentPalette? {
        guard let pixels = rgbaPixels(from: data) else {
            return nil
        }
        var components = [Double](repeating: 0, count: 15)
        let count = cadence_palette(pixels, pixels.count, &components)
        guard count > 0 else {
            return nil
        }
        return RhythmAccentPalette(
            colors: (0 ..< count).map { index in
                RhythmPulseColor(
                    red: components[index * 3],
                    green: components[index * 3 + 1],
                    blue: components[index * 3 + 2]
                )
            }
        )
    }

    private static func rgbaPixels(from data: Data) -> [UInt8]? {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }

        let maximumDimension = 64
        let scale = min(
            1,
            Double(maximumDimension) / Double(max(image.width, image.height))
        )
        let width = max(Int(Double(image.width) * scale), 1)
        let height = max(Int(Double(image.height) * scale), 1)
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }
}
