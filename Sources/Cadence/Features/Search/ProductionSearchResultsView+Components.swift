import SwiftUI

extension ProductionSearchResultsView {
    func resultButton(
        title: String,
        subtitle: String,
        symbol: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(CadenceTheme.subduedFill)
                    .clipShape(RoundedRectangle(cornerRadius: CadenceTheme.radiusControl))

                resultLabels(title: title, subtitle: subtitle)
                Spacer()
            }
            .padding(12)
            .background {
                BrowserRowSurface(
                    isSelected: isSelected,
                    isHovered: false,
                    isFocused: false
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: CadenceTheme.radiusGroup))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func mediaResultRow(
        _ result: ProductionSearchMediaResult,
        isSelected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    ProductionArtworkView(
                        model: model,
                        artworkID: result.artworkID,
                        title: result.title,
                        placeholder: result.placeholder,
                        cornerRadius: result.placeholder == .artist ? 20 : 8
                    )
                    .frame(width: 40, height: 40)
                    .clipShape(
                        result.placeholder == .artist
                            ? AnyShape(Circle())
                            : AnyShape(RoundedRectangle(cornerRadius: CadenceTheme.radiusControl))
                    )

                    resultLabels(
                        title: result.title,
                        subtitle: result.subtitle
                    )
                    Spacer(minLength: 8)
                }
                .padding(.leading, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu(content: actions) {
                Image(systemName: "ellipsis")
                    .frame(width: 30, height: 30)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .padding(.trailing, 8)
            .help("More Actions")
        }
        .background {
            BrowserRowSurface(
                isSelected: isSelected,
                isHovered: false,
                isFocused: false
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: CadenceTheme.radiusGroup))
    }

    @ViewBuilder
    func artistActions(
        _ artist: LibraryArtistProjection
    ) -> some View {
        FavoriteContextMenuItem(isFavorite: artist.isFavorite) {
            Task {
                await model.setProductionArtistFavorite(
                    artist,
                    isFavorite: !artist.isFavorite
                )
            }
        }
        Divider()
        AddArtistToPlaylistMenuItems(
            store: store,
            artistID: artist.id
        )
        Divider()
        Button(
            "Move Artist to Trash…",
            systemImage: "trash",
            role: .destructive
        ) {
            model.requestLibraryDeletion(
                kind: .artist,
                id: artist.id,
                title: artist.name
            )
        }
    }

    @ViewBuilder
    func albumActions(
        _ album: LibraryAlbumProjection
    ) -> some View {
        FavoriteContextMenuItem(isFavorite: album.isFavorite) {
            Task {
                await model.setProductionAlbumFavorite(
                    album,
                    isFavorite: !album.isFavorite
                )
            }
        }
        Divider()
        QuickAlbumTagMenuItems(
            store: store,
            albumID: album.id
        )
        AddAlbumToPlaylistMenuItems(
            store: store,
            albumID: album.id
        )
        Divider()
        Button(
            "Move Album to Trash…",
            systemImage: "trash",
            role: .destructive
        ) {
            model.requestLibraryDeletion(
                kind: .album,
                id: album.id,
                title: album.title
            )
        }
    }

    func resultLabels(
        title: String,
        subtitle: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }
}

struct ProductionSearchMediaResult {
    let title: String
    let subtitle: String
    let artworkID: UUID?
    let placeholder: ArtworkPlaceholder
}

enum SearchResultRowLayout {
    /// The horizontal result adds artwork, spacing, padding and a trailing menu.
    private static let artworkAndControlsWidth: CGFloat = 110

    static func layoutColumns(spacing: CGFloat, size: CatalogCardSize) -> [GridItem] {
        let catalog = CatalogCardLayoutMetrics.widthRange(for: size)
        return [
            GridItem(
                .adaptive(
                    minimum: catalog.lowerBound + artworkAndControlsWidth,
                    maximum: catalog.upperBound + artworkAndControlsWidth
                ),
                spacing: spacing,
                alignment: .top
            ),
        ]
    }
}
