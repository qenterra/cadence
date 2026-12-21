import Foundation

/// One identity-stable playback sequence split by `currentIndex` into history,
/// the current item, and Up Next. Mutations never move or remove history and
/// never duplicate an identity, so coordinator events can address exact tracks.
struct PlaybackQueueState: Equatable, Sendable {
    let source: PlaybackQueueSource
    private(set) var orderedTrackIDs: [UUID]
    private(set) var currentIndex: Int
    private(set) var isShuffled: Bool
    private(set) var orderRevision = UUID()

    init(
        source: PlaybackQueueSource,
        orderedTrackIDs: [UUID],
        startingAt trackID: UUID?,
        isShuffled: Bool = false
    ) {
        self.source = source
        let unique = Self.uniqueTrackIDs(orderedTrackIDs)
        self.orderedTrackIDs = unique
        currentIndex = trackID.flatMap { unique.firstIndex(of: $0) } ?? 0
        self.isShuffled = isShuffled
    }

    var currentTrackID: UUID? {
        guard orderedTrackIDs.indices.contains(currentIndex) else {
            return nil
        }
        return orderedTrackIDs[currentIndex]
    }

    var previouslyPlayedTrackIDs: [UUID] {
        guard orderedTrackIDs.indices.contains(currentIndex) else {
            return []
        }
        return Array(orderedTrackIDs[..<currentIndex])
    }

    var upNextTrackIDs: [UUID] {
        guard orderedTrackIDs.indices.contains(currentIndex) else {
            return []
        }
        return Array(orderedTrackIDs.dropFirst(currentIndex + 1))
    }

    var hasUpNext: Bool {
        orderedTrackIDs.indices.contains(currentIndex + 1)
    }

    func upcomingTrackIDs(limit: Int) -> [UUID] {
        guard limit > 0, hasUpNext else {
            return []
        }
        let startIndex = currentIndex + 1
        let endIndex = min(startIndex + limit, orderedTrackIDs.endIndex)
        return Array(orderedTrackIDs[startIndex ..< endIndex])
    }

    mutating func move(
        by offset: Int,
        wrapping: Bool,
        excluding excludedIDs: Set<UUID> = []
    ) -> UUID? {
        guard !orderedTrackIDs.isEmpty, offset != 0 else {
            return currentTrackID
        }

        var candidateIndex = currentIndex
        for _ in orderedTrackIDs.indices {
            candidateIndex += offset.signum()
            if !orderedTrackIDs.indices.contains(candidateIndex) {
                guard wrapping else {
                    return nil
                }
                candidateIndex = offset > 0
                    ? orderedTrackIDs.startIndex
                    : orderedTrackIDs.index(before: orderedTrackIDs.endIndex)
            }

            let candidateID = orderedTrackIDs[candidateIndex]
            if !excludedIDs.contains(candidateID) {
                currentIndex = candidateIndex
                return candidateID
            }
        }
        return nil
    }

    mutating func move(to trackID: UUID) -> Bool {
        guard let index = orderedTrackIDs.firstIndex(of: trackID) else {
            return false
        }
        currentIndex = index
        return true
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
            && lhs.currentIndex == rhs.currentIndex
            && lhs.isShuffled == rhs.isShuffled
            && (lhs.orderRevision == rhs.orderRevision || lhs.orderedTrackIDs == rhs.orderedTrackIDs)
    }

    mutating func setShuffled(
        _ shuffled: Bool,
        canonicalOrder: [UUID] = [],
        using generator: inout some RandomNumberGenerator
    ) {
        guard shuffled != isShuffled, let currentTrackID else {
            return
        }
        if shuffled {
            // Only Up Next is randomized. History and the current identity stay
            // fixed so enabling shuffle cannot rewrite what already happened.
            let history = previouslyPlayedTrackIDs
            let upcoming = upNextTrackIDs.shuffled(using: &generator)
            orderedTrackIDs = history + [currentTrackID] + upcoming
            orderRevision = UUID()
            currentIndex = history.count
        } else {
            _ = replaceUpNextIfChanged(canonicalUpcoming(canonicalOrder))
        }
        isShuffled = shuffled
    }

    func canonicalUpcoming(_ canonicalOrder: [UUID]) -> [UUID] {
        let upcoming = upNextTrackIDs
        let available = Set(upcoming)
        let ordered = Self.uniqueTrackIDs(canonicalOrder).filter(available.contains)
        let known = Set(ordered)
        return ordered + upcoming.filter { !known.contains($0) }
    }

    func inCanonicalOrder(_ canonicalOrder: [UUID]) -> Self {
        var copy = self
        _ = copy.replaceUpNextIfChanged(canonicalUpcoming(canonicalOrder))
        return copy
    }

    @discardableResult
    mutating func reorderUpNext(
        _ movingTrackIDs: [UUID],
        before targetTrackID: UUID?
    ) -> Bool {
        let currentUpNext = upNextTrackIDs
        let movingSet = Set(movingTrackIDs)
        let moving = currentUpNext.filter(movingSet.contains)
        guard !moving.isEmpty else {
            return false
        }

        var remaining = currentUpNext.filter { !movingSet.contains($0) }
        let insertionIndex = targetTrackID.flatMap(remaining.firstIndex)
            ?? remaining.endIndex
        remaining.insert(contentsOf: moving, at: insertionIndex)
        return replaceUpNextIfChanged(remaining)
    }

    @discardableResult
    mutating func removeUpNext(_ trackIDs: [UUID]) -> Bool {
        let removal = Set(trackIDs)
        return replaceUpNextIfChanged(
            upNextTrackIDs.filter { !removal.contains($0) }
        )
    }

    @discardableResult
    mutating func clearUpNext() -> Bool {
        replaceUpNextIfChanged([])
    }

    @discardableResult
    mutating func playNext(_ trackIDs: [UUID]) -> Bool {
        let fixed = Set(
            previouslyPlayedTrackIDs + [currentTrackID].compactMap(\.self)
        )
        let requested = Self.uniqueTrackIDs(trackIDs, excluding: fixed)
        guard !requested.isEmpty else {
            return false
        }
        let requestedSet = Set(requested)
        return replaceUpNextIfChanged(
            requested + upNextTrackIDs.filter { !requestedSet.contains($0) }
        )
    }

    @discardableResult
    mutating func addToEnd(_ trackIDs: [UUID]) -> Bool {
        let additions = Self.uniqueTrackIDs(trackIDs, excluding: Set(orderedTrackIDs))
        guard !additions.isEmpty else {
            return false
        }
        return replaceUpNextIfChanged(upNextTrackIDs + additions)
    }

    private static func uniqueTrackIDs(_ ids: [UUID], excluding excluded: Set<UUID> = []) -> [UUID] {
        var seen = excluded
        return ids.filter { seen.insert($0).inserted }
    }

    private mutating func replaceUpNextIfChanged(
        _ replacement: [UUID]
    ) -> Bool {
        guard replacement != upNextTrackIDs, let currentTrackID else {
            return false
        }
        let history = previouslyPlayedTrackIDs
        orderedTrackIDs = history + [currentTrackID] + replacement
        orderRevision = UUID()
        currentIndex = history.count
        return true
    }
}

enum PlaybackQueuePresentation {
    static let maximumUpNextCount = 5

    static func upNextTrackIDs(
        for queue: PlaybackQueueState
    ) -> [UUID] {
        queue.upcomingTrackIDs(limit: maximumUpNextCount)
    }

    static func trackIDs(
        for queue: PlaybackQueueState
    ) -> [UUID] {
        [queue.currentTrackID].compactMap(\.self)
            + upNextTrackIDs(for: queue)
    }
}
