import AppKit
@testable import Cadence
import QenTerraDesignTokens
import SwiftUI
import Testing

struct SemanticLayoutTests {
    @Test("Horizontal search results reserve artwork and menu space before sizing labels")
    func searchResultRowsReserveRoomForTheirLabels() {
        let minimums: [(CatalogCardSize, CGFloat)] = [
            (.small, 246), (.automatic, 274), (.medium, 294), (.large, 334),
        ]
        for (size, expectedMinimum) in minimums {
            let item = SearchResultRowLayout.layoutColumns(spacing: 12, size: size).first
            guard let item, case let .adaptive(minimum, maximum) = item.size else {
                Issue.record("Search should keep an adaptive row grid")
                continue
            }
            #expect(minimum == expectedMinimum)
            #expect(maximum > minimum)
        }
    }

    @Test("Empty playlists keep playback controls disabled")
    func emptyPlaylistPlaybackControlsStayDisabled() {
        #expect(
            !PlaylistPlaybackPresentation.isEnabled(
                ownsLoadedTracks: true,
                trackCount: 0
            )
        )
        #expect(
            PlaylistPlaybackPresentation.isEnabled(
                ownsLoadedTracks: true,
                trackCount: 1
            )
        )
        #expect(
            !PlaylistPlaybackPresentation.isEnabled(
                ownsLoadedTracks: false,
                trackCount: 4
            )
        )
    }

    @Test("Product spacing aliases follow the four-point rhythm")
    func semanticSpacingRhythm() {
        let values = [
            CadenceLayout.textStack,
            CadenceLayout.compactGap,
            CadenceLayout.controlGap,
            CadenceLayout.contentGap,
            CadenceLayout.panelInset,
            CadenceLayout.pageInset,
            CadenceLayout.sectionGap,
        ]

        #expect(values.allSatisfy { $0 > 0 && $0.truncatingRemainder(dividingBy: 4) == 0 })
        #expect(CadenceLayout.pageInset == 24)
        #expect(CadenceLayout.sectionGap == 32)
        let shared = DesignProductMetrics.cadence
        #expect(CadenceLayout.textStack == CGFloat(shared.textStack))
        #expect(CadenceLayout.compactGap == CGFloat(shared.compactGap))
        #expect(CadenceLayout.controlGap == CGFloat(shared.controlGap))
        #expect(CadenceLayout.contentGap == CGFloat(shared.contentGap))
        #expect(CadenceLayout.panelInset == CGFloat(shared.panelInset))
        #expect(CadenceLayout.pageInset == CGFloat(shared.pageInset))
        #expect(CadenceLayout.sectionGap == CGFloat(shared.sectionGap))
        #expect(CadenceLayout.rowHeight == CGFloat(shared.rowHeight))
        #expect(
            CadenceLayout.readableContentWidth
                == CGFloat(shared.readableContentWidth)
        )
    }

    @Test("Shared workspace metrics use semantic product roles")
    func sharedWorkspaceMetrics() {
        #expect(WorkspaceLayout.pageInset == CadenceLayout.pageInset)
        #expect(WorkspaceLayout.listInset == CadenceLayout.compactGap)
        #expect(WorkspaceLayout.rowHeight == CadenceLayout.rowHeight)
        #expect(TrackTableColumnPolicy.horizontalInset == CadenceLayout.pageInset)
        #expect(TrackTableColumnPolicy.columnSpacing == CadenceLayout.controlGap)
    }

    @Test("Empty library placeholders stay centered in the whole workspace")
    func emptyLibraryWindowCenter() {
        let bounds = CGRect(x: 40, y: 80, width: 1200, height: 900)

        #expect(
            WindowCenteredContentStateLayout.center(in: bounds)
                == CGPoint(x: 640, y: 530)
        )
    }

    @MainActor
    @Test("Small Home artwork cards hug their content")
    func smallHomeArtworkCardHugsContent() {
        let model = CadenceAppModel.testFixture()
        let track = LibraryTrackProjection(
            id: UUID(),
            title: "Rampant",
            artistID: nil,
            artist: "Veilr",
            albumID: nil,
            album: "Unknown Album",
            duration: 180,
            year: nil,
            codec: "FLAC",
            sampleRate: 48000,
            channelCount: 2,
            bitDepth: 24,
            isFavorite: false,
            customArtworkID: nil,
            artworkID: nil,
            relativeMediaPath: "Media/rampant.flac",
            lastPlayedAt: nil,
            hasSynchronizedLyrics: false
        )
        let cardWidth: CGFloat = 148
        let hostingView = NSHostingView(
            rootView: HomeTrackTile(
                model: model,
                track: track,
                queue: [track],
                queueSource: .adHoc
            )
            .frame(width: cardWidth)
            .fixedSize(horizontal: false, vertical: true)
        )

        hostingView.layoutSubtreeIfNeeded()

        #expect(hostingView.fittingSize.width == cardWidth)
        #expect(hostingView.fittingSize.height <= 208)
    }

    @Test("Catalog grids add useful columns without inflating artwork")
    func adaptiveCatalogCardMetrics() {
        let widths: [CGFloat] = [640, 960, 1280]
        let spacing = CadenceLayout.contentGap
        let columns = widths.map {
            CatalogCardLayoutMetrics.columns(
                availableWidth: $0,
                spacing: spacing
            )
        }

        #expect(CatalogCardLayoutMetrics.minimumCardWidth == 164)
        #expect(CatalogCardLayoutMetrics.maximumCardWidth == 196)
        #expect(columns.map(\.count) == [3, 5, 7])
        for (availableWidth, columnSet) in zip(widths, columns) {
            var resolvedWidths: [CGFloat] = []
            for column in columnSet {
                guard case let .fixed(width) = column.size else {
                    Issue.record("Catalog width calculation must be deterministic")
                    continue
                }
                resolvedWidths.append(width)
                #expect(
                    width >= CatalogCardLayoutMetrics.minimumCardWidth
                )
                #expect(
                    width <= CatalogCardLayoutMetrics.maximumCardWidth
                )
            }
            let occupiedWidth = resolvedWidths.reduce(0, +)
                + CGFloat(max(columnSet.count - 1, 0)) * spacing
            #expect(occupiedWidth <= availableWidth)
            #expect(
                availableWidth - occupiedWidth
                    < CatalogCardLayoutMetrics.minimumCardWidth + spacing
            )
        }

        let layoutColumn = CatalogCardLayoutMetrics.layoutColumns(
            spacing: spacing
        )[0]
        if case let .adaptive(minimum, maximum) = layoutColumn.size {
            #expect(minimum == CatalogCardLayoutMetrics.minimumCardWidth)
            #expect(maximum == CatalogCardLayoutMetrics.maximumCardWidth)
        } else {
            Issue.record("Runtime catalog grid must use adaptive columns")
        }
    }

    @Test("Primary layout regions use bounded semantic metrics")
    func primaryRegionMetrics() {
        #expect(NavigationRailMetrics.rowHeight == CadenceLayout.rowHeight)
        #expect(NavigationRailMetrics.horizontalInset == CadenceLayout.compactGap)
        #expect(CadenceLayout.readableContentWidth == 760)
    }

    @Test("The transport keeps updating while playing but schedules no idle wakeups")
    func playerBarSchedulesOnlyAdvancingProgress() {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        for playing in [true, false] {
            for hasItem in [true, false] {
                for suspended in [true, false] {
                    let schedule = PlayerBarProgressSchedule(
                        isPlaying: playing, hasPlaybackItem: hasItem, isSuspended: suspended
                    )
                    let entries = schedule.entries(from: start, mode: .normal).prefix(3)
                    let offsets = entries.map { $0.timeIntervalSince(start) }
                    #expect(offsets == (playing && hasItem && !suspended ? [0, 0.5, 1] : [0]))
                }
            }
        }
    }

    @Test("An internal track exposes its favorite action in transport")
    func playerBarFavoritePlacement() {
        #expect(
            PlayerBarFavoriteRegion.resolve(
                hasPlaybackItem: true,
                isExternal: false
            ) == .transport
        )
        #expect(
            PlayerBarFavoriteRegion.resolve(
                hasPlaybackItem: true,
                isExternal: true
            ) == .hidden
        )
        #expect(
            PlayerBarFavoriteRegion.resolve(
                hasPlaybackItem: false,
                isExternal: false
            ) == .hidden
        )
    }

    @Test("Home puts tags above listening shelves by default")
    func homeSectionOrder() {
        #expect(HomeContentSection.personalizedOrder == [
            .tags,
            .recentlyPlayed,
            .pinned,
            .favorites,
        ])
        #expect(ImportMusicDropOverlayMetrics.minimumWidth >= 640)
        #expect(ImportMusicDropOverlayMetrics.minimumHeight >= 420)
    }
}
