import AppKit
@testable import Cadence
import Foundation
import Testing

struct NavigationRailTests {
    @MainActor
    @Test("Command state clears after application or window focus loss")
    func commandStateClearsOnDeactivation() {
        let state = NavigationRailCommandState()

        state.update(modifierFlags: [.command])
        #expect(state.isPressed)

        state.reset()
        state.reset()
        #expect(!state.isPressed)
    }

    @MainActor
    @Test(
        "Command observer resets on both app and window deactivation",
        .appKitExclusive
    )
    func commandObserverHandlesFocusLossNotifications() async {
        let center = NotificationCenter()
        let applicationDidResignActive = Notification.Name(
            "CadenceTests.applicationDidResignActive"
        )
        let windowDidResignKey = Notification.Name(
            "CadenceTests.windowDidResignKey"
        )
        let state = NavigationRailCommandState()
        let coordinator = CommandModifierObserver.Coordinator(
            state: state,
            notificationCenter: center,
            focusLossNotifications: [
                applicationDidResignActive,
                windowDidResignKey,
            ]
        )
        coordinator.start()
        defer { coordinator.stop() }

        state.update(modifierFlags: [.command])
        center.post(name: applicationDidResignActive, object: nil)
        await Task.yield()
        #expect(!state.isPressed)

        state.update(modifierFlags: [.command])
        center.post(name: windowDidResignKey, object: nil)
        await Task.yield()
        #expect(!state.isPressed)
    }

    @MainActor
    @Test("Command overlay activation preserves every destination route")
    func commandOverlayActivatesEveryDestination() {
        let destinations = NavigationRailConfiguration.configurableDestinations
            + [.trash]
        var selection = NavigationDestination.home

        for destination in destinations {
            NavigationRailCommandInteraction.activate(
                destination,
                selection: &selection
            )
            #expect(selection == destination)
        }
    }

    @Test("Navigation rows keep selection surfaces visually separate")
    func navigationRowSpacing() {
        #expect(NavigationRailMetrics.rowSpacing == 2)
    }

    @Test("Navigation rail order is sanitized and hidden pages stay hidden")
    func navigationConfiguration() throws {
        let favorites = try #require(
            NavigationDestination(rawValue: "favorites")
        )
        let visible = NavigationRailConfiguration.visibleDestinations(
            orderRawValue: "tags,albums,tags,settings,unknown",
            hiddenRawValue: "library,trash"
        )

        #expect(visible == [
            .tags,
            .albums,
            .home,
            favorites,
            .allTracks,
            .artists,
            .playlists,
            .smartCollections,
            .importMusic,
        ])
        #expect(!visible.contains(.library))
        #expect(!visible.contains(.trash))
        #expect(Set(visible).count == visible.count)
        #expect(
            Set(visible).isSubset(
                of: Set(
                    NavigationRailConfiguration.configurableDestinations
                )
            )
        )
    }

    @Test("Navigation uses distinct Browse and Tracks labels")
    func navigationDestinationTitles() {
        #expect(NavigationDestination.library.title == "Browse")
        #expect(NavigationDestination.allTracks.title == "Tracks")
        #expect(
            NavigationDestination.library.accessibilityDescription
                == "Browse artists, albums, and tracks"
        )
        #expect(
            NavigationDestination.allTracks.accessibilityDescription
                == "View every track in the library"
        )
    }

    @Test("Navigation destinations form stable semantic sections")
    func navigationSections() {
        #expect(
            NavigationRailConfiguration.visibleSections(
                orderRawValue: NavigationRailConfiguration.defaultOrderRawValue,
                hiddenRawValue: ""
            ) == [
                NavigationRailSection(
                    group: .listen,
                    destinations: [.home, .favorites]
                ),
                NavigationRailSection(
                    group: .library,
                    destinations: [.library, .allTracks, .albums, .artists]
                ),
                NavigationRailSection(
                    group: .organize,
                    destinations: [
                        .playlists,
                        .smartCollections,
                        .tags,
                        .importMusic,
                    ]
                ),
            ]
        )
        #expect(NavigationRailGroup.allCases.map(\.title) == [
            "Listen",
            "Library",
            "Organize",
        ])
    }

    @Test("Saved order is preserved only inside each semantic section")
    func groupedNavigationPersistence() {
        let sections = NavigationRailConfiguration.visibleSections(
            orderRawValue: "tags,artists,home,importMusic,albums,favorites,"
                + "library,playlists,smartCollections,allTracks",
            hiddenRawValue: "importMusic,albums"
        )

        #expect(sections == [
            NavigationRailSection(
                group: .listen,
                destinations: [.home, .favorites]
            ),
            NavigationRailSection(
                group: .library,
                destinations: [.artists, .library, .allTracks]
            ),
            NavigationRailSection(
                group: .organize,
                destinations: [.tags, .playlists, .smartCollections]
            ),
        ])
    }

    @Test("Home keeps its saved position when rail order is restored")
    func homeKeepsPersistedNavigationOrder() throws {
        let favorites = try #require(
            NavigationDestination(rawValue: "favorites")
        )
        let restored = NavigationRailConfiguration.orderedDestinations(
            from: "albums,artists,home,library"
        )

        #expect(restored == [
            .albums,
            .artists,
            .home,
            .library,
            favorites,
            .allTracks,
            .playlists,
            .smartCollections,
            .tags,
            .importMusic,
        ])
    }

    @Test("Original destinations stay separate and Favorites has its own route")
    func standaloneNavigationDestinations() throws {
        let favorites = try #require(
            NavigationDestination(rawValue: "favorites")
        )
        #expect(NavigationRailConfiguration.configurableDestinations == [
            .home,
            favorites,
            .library,
            .allTracks,
            .albums,
            .artists,
            .playlists,
            .smartCollections,
            .tags,
            .importMusic,
        ])
        #expect(FavoriteCatalogSection.allCases.map(\.title) == [
            "Tracks",
            "Albums",
            "Artists",
        ])
    }

    @Test("New navigation profiles start expanded and every destination symbol is unique")
    func navigationDefaults() {
        #expect(NavigationRailConfiguration.defaultIsExpanded)
        #expect(
            Set(NavigationDestination.allCases.map(\.symbolName)).count
                == NavigationDestination.allCases.count
        )
        #expect(
            NavigationDestination.allCases.allSatisfy {
                NSImage(
                    systemSymbolName: $0.symbolName,
                    accessibilityDescription: nil
                ) != nil
            }
        )
    }

    @Test("Every navigation destination, including Home, moves freely")
    func navigationReordering() throws {
        let favorites = try #require(
            NavigationDestination(rawValue: "favorites")
        )
        let destinations = [
            NavigationDestination.home,
            favorites,
            .library,
            .allTracks,
        ]

        #expect(
            NavigationRailConfiguration.moving(
                .allTracks,
                to: favorites,
                in: destinations
            ) == [.home, .allTracks, favorites, .library]
        )
        #expect(
            NavigationRailConfiguration.moving(
                .library,
                to: .home,
                in: destinations
            ) == [.library, .home, favorites, .allTracks]
        )
        #expect(
            NavigationRailConfiguration.moving(
                .home,
                to: .allTracks,
                in: destinations
            ) == [favorites, .library, .allTracks, .home]
        )
        #expect(
            NavigationRailConfiguration.moving(
                .home,
                to: .home,
                in: destinations
            ) == destinations
        )
    }

    @Test("Cross-category navigation order is persisted without duplicates")
    func crossCategoryNavigationReordering() throws {
        let original = NavigationRailConfiguration.configurableDestinations
        let tagsBeforeAlbums = NavigationRailConfiguration.moving(
            .tags,
            to: .albums,
            in: original
        )
        let artistsAfterImport = NavigationRailConfiguration.moving(
            .artists,
            to: .importMusic,
            in: tagsBeforeAlbums
        )

        let tagsIndex = try #require(tagsBeforeAlbums.firstIndex(of: .tags))
        let albumsIndex = try #require(tagsBeforeAlbums.firstIndex(of: .albums))
        #expect(tagsIndex < albumsIndex)
        #expect(artistsAfterImport.first == .home)
        #expect(artistsAfterImport.last == .artists)
        #expect(Set(artistsAfterImport).count == original.count)
        #expect(Set(artistsAfterImport) == Set(original))

        let homeAfterArtists = NavigationRailConfiguration.moving(
            .home,
            to: .artists,
            in: original
        )
        #expect(
            NavigationRailConfiguration.orderedDestinations(
                from: NavigationRailConfiguration.encode(homeAfterArtists)
            ) == homeAfterArtists
        )
    }

    @Test("Collapsed navigation selection is a symmetric square")
    func navigationRailGeometry() {
        #expect(
            NavigationRailMetrics.contentWidth(isExpanded: false)
                == NavigationRailMetrics.collapsedWidth
                - NavigationRailMetrics.horizontalInset * 2
        )
        #expect(
            NavigationRailMetrics.contentWidth(isExpanded: true)
                == NavigationRailMetrics.expandedWidth
                - NavigationRailMetrics.horizontalInset * 2
        )
        #expect(
            NavigationRailMetrics.rowWidth(isExpanded: false)
                == NavigationRailMetrics.rowHeight
        )
    }

    @Test("Navigation rail keeps icons on one axis in both widths")
    func navigationRailIconAxis() {
        #expect(
            NavigationRailMetrics.iconCenterX(isExpanded: false)
                == NavigationRailMetrics.iconCenterX(isExpanded: true)
        )
        #expect(
            NavigationRailMetrics.iconCenterX(isExpanded: false)
                == NavigationRailMetrics.collapsedWidth / 2
        )
    }

    @Test("Navigation rail metrics retain row size, spacing, and chrome inset")
    func navigationRailMetrics() {
        #expect(NavigationRailMetrics.rowHeight == 48)
        #expect(NavigationRailMetrics.rowSpacing > 0)
        #expect(NavigationRailMetrics.rowSurfaceInset > 0)
    }

    @Test("Navigation expansion keeps visible copy separate from assistive copy")
    func navigationExpansionCopy() {
        let configuration = NavigationRailConfiguration.expansion
        #expect(configuration.expandedTitle == "Collapse")
        #expect(configuration.expandedAccessibilityLabel == "Collapse Sidebar")
        #expect(configuration.collapsedAccessibilityLabel == "Expand Sidebar")
    }

    @Test("Navigation controls do not animate shared symbols when pressed")
    func navigationControlPressPresentation() {
        #expect(
            CadenceRowButtonPressPresentation.opacity(isPressed: true) == 0.72
        )
    }

    @Test("Navigation rail maps product selection, hover, and focus independently")
    func navigationRailSharedSurfaceContract() {
        let selected = BrowserRowVisualState(isSelected: true, isHovered: true)
        let hovered = BrowserRowVisualState(isSelected: false, isHovered: true)
        let focused = BrowserRowVisualState(isSelected: false, isFocused: true)

        #expect(selected.selectionAdornment == .fill)
        #expect(!selected.hasHoverFill)
        #expect(hovered.selectionAdornment == .none)
        #expect(hovered.hasHoverFill)
        #expect(focused.outlinePresentation == .focus)
        #expect(focused.borderWidth == 0.5)
    }
}
