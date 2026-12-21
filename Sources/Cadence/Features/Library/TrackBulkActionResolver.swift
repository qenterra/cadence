import Foundation

enum TrackBulkAction: Equatable, Sendable {
    case playNext
    case addToQueue
    case assignTags
    case addToPlaylist
    case moveToTrash
    case removeFromPlaylist(UUID)
    case manualSmartCollectionMembership(UUID)

    var changesSmartCollectionMembership: Bool {
        if case .manualSmartCollectionMembership = self {
            return true
        }
        return false
    }
}

enum TrackBulkActionResolver {
    static func actions(
        for context: TrackTableContext
    ) -> [TrackBulkAction] {
        var result: [TrackBulkAction] = [
            .playNext,
            .addToQueue,
            .assignTags,
            .addToPlaylist,
        ]
        if case let .playlist(playlistID) = context {
            result.append(.removeFromPlaylist(playlistID))
        }
        result.append(.moveToTrash)
        return result
    }

    static func defaultDelete(
        for context: TrackTableContext
    ) -> TrackBulkAction {
        if case let .playlist(playlistID) = context {
            return .removeFromPlaylist(playlistID)
        }
        return .moveToTrash
    }

    static func orderedSelection(
        selectedIDs: Set<UUID>,
        visibleOrder: [UUID]
    ) -> [UUID] {
        guard visibleOrder.count >= 4096, !selectedIDs.isEmpty else {
            return visibleOrder.filter(selectedIDs.contains)
        }
        let selected = selectedIDs.map(\.uuid)
        let visible = visibleOrder.map(\.uuid)
        var mask = [UInt8](repeating: 0, count: visible.count)
        selected.withUnsafeBytes { selectedBytes in
            visible.withUnsafeBytes { visibleBytes in
                cadence_selection(
                    selectedBytes.bindMemory(to: UInt8.self).baseAddress,
                    selected.count,
                    visibleBytes.bindMemory(to: UInt8.self).baseAddress,
                    visible.count,
                    &mask
                )
            }
        }
        return zip(visibleOrder, mask).compactMap { id, selected in selected == 0 ? nil : id }
    }
}
