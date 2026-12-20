@testable import Cadence
import Foundation
import Testing

struct HomeMotionTests {
    @Test("Home shelf navigation does not animate the full shelf or wait for feedback")
    func shelfNavigationRemainsImmediate() throws {
        let source = try featureSource("Features/Home/ProductionHomeShelfSupport.swift")
        #expect(source.contains("proxy.scrollTo(HomeHorizontalShelfEdge.leading"))
        #expect(source.contains("proxy.scrollTo(HomeHorizontalShelfEdge.trailing"))
        #expect(!source.contains("withAnimation("))
        #expect(!source.contains("asyncAfter"))
        #expect(!source.contains("Task.sleep"))
    }

    @Test("Home hover feedback stops at the accessory instead of animating the media tile")
    func hoverIsConfinedToTheAccessory() throws {
        let source = try featureSource("Features/Home/ProductionHomeSupport.swift")
        let accessory = try #require(source.range(of: "} trailingAccessory:"))
        let action = try #require(source.range(of: "} action:", range: accessory.upperBound ..< source.endIndex))
        #expect(source[accessory.upperBound ..< action.lowerBound].contains("value: isEmphasized"))
        #expect(!source[action.upperBound...].contains("value: isEmphasized"))
        let accessoryBody = source[accessory.upperBound ..< action.lowerBound]
        #expect(accessoryBody.contains("isContainerFocused"))
        #expect(accessoryBody.contains("isContainerHovered"))
    }

    @Test("Reorder animations follow the current accessibility preference")
    func reorderRespectsReduceMotion() throws {
        for path in [
            "Components/NavigationRail.swift",
            "Features/Settings/SettingsSidebarCard.swift",
            "Features/Settings/SettingsHomeSectionsCard.swift",
        ] {
            let source = try featureSource(path)
            #expect(source.contains("accessibilityReduceMotion"), "\(path)")
            #expect(!source.contains("withAnimation(.smooth"), "\(path)")
        }
    }

    @Test("Press is immediate; only release has a short, interruptible animation")
    func arrowFeedback() {
        let pressed = HomeShelfArrowFeedback(isPressed: true, reduceMotion: false)
        #expect(pressed.glyphScale < 1)
        #expect(pressed.glyphScale >= 0.9)
        #expect(pressed.emphasizesOutline)
        #expect(pressed.releaseDuration == nil)
        let released = HomeShelfArrowFeedback(isPressed: false, reduceMotion: false)
        #expect(released.glyphScale == 1)
        #expect(!released.emphasizesOutline)
        #expect(released.releaseDuration == CadenceTheme.motionPress)
        #expect(CadenceTheme.motionPress > 0 && CadenceTheme.motionPress <= 0.1)
    }

    @Test("Reduce Motion keeps a stationary, visible pressed state and disables release animation")
    func stationaryArrowFeedback() {
        for isPressed in [true, false] {
            let feedback = HomeShelfArrowFeedback(isPressed: isPressed, reduceMotion: true)
            #expect(feedback.glyphScale == 1)
            #expect(feedback.emphasizesOutline == isPressed)
            #expect(feedback.releaseDuration == nil)
        }
    }

    @Test("The Home settings checkbox provides named move actions and a focused key command")
    func homeSectionAccessibleInputs() throws {
        let source = try featureSource("Features/Settings/SettingsHomeSectionsCard.swift")
        #expect(source.contains(".accessibilityActions"))
        #expect(source.contains("Button(\"Move Up\")"))
        #expect(source.contains("Button(\"Move Down\")"))
        #expect(source.contains(".onKeyPress("))
    }

    @Test("Option plus an arrow moves one position and never wraps or consumes unrelated navigation")
    func homeSectionMoveBoundaries() {
        let sections: [HomeContentSection] = [.favorites, .pinned, .tags]
        let top = HomeSectionMoveTargets(section: .favorites, in: sections)
        let middle = HomeSectionMoveTargets(section: .pinned, in: sections)
        let bottom = HomeSectionMoveTargets(section: .tags, in: sections)
        #expect(top.up == nil && top.down == .pinned)
        #expect(middle.up == .favorites && middle.down == .tags)
        #expect(bottom.up == .pinned && bottom.down == nil)
        #expect(top.target(for: .upArrow, modifiers: .option) == nil)
        #expect(middle.target(for: .upArrow, modifiers: .option) == .favorites)
        #expect(middle.target(for: .downArrow, modifiers: .option) == .tags)
        #expect(middle.target(for: .downArrow, modifiers: []) == nil)
        #expect(middle.target(for: .downArrow, modifiers: [.control, .option]) == nil)
        #expect(middle.target(for: .leftArrow, modifiers: .option) == nil)
        let missing = HomeSectionMoveTargets(section: .recentlyPlayed, in: sections)
        #expect(missing.up == nil && missing.down == nil)
    }

    private func featureSource(_ path: String) throws -> String {
        try String(
            contentsOf: TestProjectResources.root().appending(path: "Sources/Cadence/\(path)"),
            encoding: .utf8
        )
    }
}
