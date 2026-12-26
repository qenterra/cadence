// Host-only setup for the existing pixel-exact screenshot suite.
// Never scale captured images or replace the approved 2x baselines.
import CoreGraphics
import Foundation

struct RasterMode {
    let width: Int
    let height: Int
    let pixelsWide: Int
    let pixelsHigh: Int

    var fitsFixtures: Bool {
        width >= 1512 && height >= 982 && pixelsWide == width * 2 && pixelsHigh == height * 2
    }

    var description: String {
        "\(width)x\(height) pt / \(pixelsWide)x\(pixelsHigh) px"
    }
}

func raster(_ mode: CGDisplayMode) -> RasterMode {
    RasterMode(width: mode.width, height: mode.height, pixelsWide: mode.pixelWidth, pixelsHigh: mode.pixelHeight)
}

func selectedIndex(_ candidates: [RasterMode]) -> Int? {
    candidates.indices.filter { candidates[$0].fitsFixtures }.min {
        let lhs = candidates[$0].width * candidates[$0].height
        let rhs = candidates[$1].width * candidates[$1].height
        return lhs == rhs ? $0 < $1 : lhs < rhs
    }
}

func verifySelection() {
    let one = RasterMode(width: 1920, height: 1080, pixelsWide: 1920, pixelsHigh: 1080)
    let tiny = RasterMode(width: 1280, height: 720, pixelsWide: 2560, pixelsHigh: 1440)
    let exact = RasterMode(width: 1512, height: 982, pixelsWide: 3024, pixelsHigh: 1964)
    let large = RasterMode(width: 1920, height: 1080, pixelsWide: 3840, pixelsHigh: 2160)
    precondition(selectedIndex([one, tiny]) == nil)
    precondition(selectedIndex([one, tiny, large, exact]) == 3)
    precondition(selectedIndex([exact, exact]) == 0)
    print("Display profile selection passed.")
}

func configure() {
    let environment = ProcessInfo.processInfo.environment
    guard environment["GITHUB_ACTIONS"] == "true", environment["RUNNER_OS"] == "macOS",
          environment["CADENCE_CONFIGURE_RUNNER_DISPLAY"] == "1"
    else {
        print("Display setup is restricted to the opted-in macOS CI step.")
        exit(2)
    }
    let display = CGMainDisplayID()
    guard let current = CGDisplayCopyDisplayMode(display) else {
        print("No active display mode. The unchanged native suite will report rendering failures.")
        return
    }
    print("Current CI display: \(raster(current).description)")
    guard !raster(current).fitsFixtures else { return }
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    let available = (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? [])
        .filter { $0.isUsableForDesktopGUI() }
    let candidates = available.map(raster)
    guard let index = selectedIndex(candidates) else {
        let descriptions = Set(candidates.map(\.description)).sorted().joined(separator: "; ")
        print("No eligible native 2x display mode. Available: \(descriptions)")
        print("The full test suite still runs; no resampling, recording or tolerance changes.")
        return
    }
    let error = CGDisplaySetDisplayMode(display, available[index], nil)
    guard error == .success else {
        print("Core Graphics refused the CI display request (\(error.rawValue)). The full suite still runs.")
        return
    }
    if let actual = CGDisplayCopyDisplayMode(display) {
        print("Configured CI display: \(raster(actual).description)")
    }
}

if CommandLine.arguments.dropFirst().elementsEqual(["--self-test"]) {
    verifySelection()
} else if CommandLine.arguments.count == 1 {
    configure()
} else {
    exit(2)
}
