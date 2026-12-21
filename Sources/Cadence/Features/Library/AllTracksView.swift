import SwiftUI

struct AllTracksView: View {
    @Bindable var model: CadenceAppModel
    @Bindable var store: LibraryStore
    @State private var selection: Set<UUID> = []

    var body: some View {
        Group {
            if store.availability != .loading,
               store.catalogCounts.liveTrackCount == 0 {
                WindowCenteredContentStatePage {
                    EmptyLibraryView(
                        title: "No Tracks",
                        description: "Import music to start listening."
                    ) {
                        model.requestNavigationDestination(.importMusic)
                    }
                } header: {
                    header
                }
            } else {
                VStack(spacing: 0) {
                    header
                    tracksContent
                }
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .background(CadenceTheme.contentBackground)
        .task(id: trackWindowConfigurationID) {
            await store.allTracksWindow?.configure(
                totalCount: store.catalogCounts.liveTrackCount,
                query: store.trackQuery,
                contentVersion: store.allTracksWindowContentVersion
            )
        }
    }

    @ViewBuilder
    private var tracksContent: some View {
        if store.availability == .loading,
           store.catalogCounts.liveTrackCount == 0 {
            ProgressView("Loading Tracks")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let window = store.allTracksWindow {
            windowContent(window)
        } else {
            ProductionTrackList(
                model: model,
                tracks: store.tracks,
                contentVersion: store.tracksVersion,
                queueSource: .allTracks,
                onReachEnd: {
                    await store.loadNextTracks()
                },
                repositorySortAction: { sort in
                    await store.sortTracks(sort)
                },
                selection: $selection,
                refreshAction: {
                    await store.refresh(.allTracks)
                }
            )
            .padding(.bottom, CadenceLayout.pageInset)
        }
    }

    @ViewBuilder
    private func windowContent(_ window: LibraryTrackWindow) -> some View {
        switch window.firstPageState {
        case .idle, .loading:
            ProgressView("Loading Tracks")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(message):
            ContentUnavailableView(
                "Couldn’t Load Tracks",
                systemImage: "exclamationmark.triangle",
                description: Text(
                    ProductErrorMessage(
                        detail: message,
                        preservedState: String(localized: "Your library is unchanged."),
                        recoveryAction: String(localized: "Try again.")
                    ).text
                )
            )
            .overlay(alignment: .bottom) {
                Button("Try Again") {
                    Task {
                        await window.retryFirstPage()
                    }
                }
                .buttonStyle(.borderedProminent)
                .padding(.bottom, CadenceLayout.sectionGap)
            }
        case .ready:
            NativeAllTracksTable(
                model: model,
                window: window,
                repositorySortAction: { sort in
                    await store.sortTracks(sort)
                },
                refreshAction: {
                    await store.refresh(.allTracks)
                },
                selection: $selection
            )
            .padding(.bottom, CadenceLayout.pageInset)
        }
    }

    private var trackWindowConfigurationID: AllTracksWindowConfigurationID {
        AllTracksWindowConfigurationID(
            totalCount: store.catalogCounts.liveTrackCount,
            query: store.trackQuery,
            contentVersion: store.allTracksWindowContentVersion
        )
    }

    private var header: some View {
        CadencePageHeader(
            NavigationDestination.allTracks.title,
            subtitle: CatalogCountCaption.tracks(store.catalogCounts.liveTrackCount)
        ) {
            Button("Shuffle", systemImage: "shuffle") {
                guard let first = store.tracks.randomElement() else {
                    return
                }
                model.playProductionTrack(
                    first,
                    within: store.tracks,
                    source: .allTracks,
                    isShuffled: true
                )
            }
            .disabled(store.tracks.isEmpty)
            Button("Play", systemImage: "play.fill") {
                guard let first = store.tracks.first else {
                    return
                }
                model.playProductionTrack(
                    first,
                    within: store.tracks,
                    source: .allTracks
                )
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.tracks.isEmpty)
        }
        .padding(.horizontal, CadenceLayout.pageInset)
        .padding(.top, CadenceLayout.pageInset)
        .padding(.bottom, CadenceLayout.contentGap)
    }
}

private struct AllTracksWindowConfigurationID: Equatable {
    let totalCount: Int
    let query: LibraryTrackQuery
    let contentVersion: TrackTableContentVersion
}
