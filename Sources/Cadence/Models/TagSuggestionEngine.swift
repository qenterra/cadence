import Foundation

struct TagSuggestionEngine {
    let tracks: [TrackPreview]
    let tags: [TagPreview]
    let assignments: Set<TagAssignmentPreview>
    let exclusions: Set<TagExclusionPreview>
    let dismissals: Set<TagSuggestionDismissal>

    func suggestions(
        for targets: [TagAssignmentTarget]
    ) -> [TagSuggestion] {
        guard !targets.isEmpty else { return [] }
        let index = TagEvidenceIndex(
            tracks: tracks,
            tagIDs: Set(tags.map(\.id)),
            assignments: assignments,
            exclusions: exclusions
        )
        let candidates = targets.flatMap { self.candidates(for: $0, index: index) }
        let groupedCandidates = Dictionary(grouping: candidates, by: \.tag.id)

        return groupedCandidates.compactMap { _, candidates in
            guard let bestCandidate = candidates.min(by: candidateComesBefore) else {
                return nil
            }
            let supportedTargets = Set(candidates.map(\.target))
            let eligibleTargets = targets.filter(supportedTargets.contains)
            return TagSuggestion(
                tag: bestCandidate.tag,
                evidence: bestCandidate.evidence,
                supportCount: bestCandidate.supportCount,
                reason: bestCandidate.reason,
                eligibleTargets: eligibleTargets,
                selectionCount: targets.count
            )
        }
        .sorted(by: suggestionComesBefore)
    }
}

private extension TagSuggestionEngine {
    private func candidates(
        for target: TagAssignmentTarget,
        index: TagEvidenceIndex
    ) -> [TagSuggestionCandidate] {
        let ineligibleTagIDs = ineligibleTagIDs(for: target)
        let evidence = index.evidence(for: target)
        return tags.compactMap { tag in
            guard !ineligibleTagIDs.contains(tag.id),
                  let best = evidence[tag.id]?.min(by: evidenceComesBefore) else {
                return nil
            }
            return TagSuggestionCandidate(
                tag: tag,
                target: target,
                evidence: best.kind,
                supportCount: best.supportCount,
                reason: best.reason
            )
        }
    }

    private func ineligibleTagIDs(
        for target: TagAssignmentTarget
    ) -> Set<TagPreview.ID> {
        var tagIDs = effectiveTagIDs(for: target)
        switch target {
        case let .track(trackID):
            tagIDs.formUnion(
                exclusions
                    .filter { $0.trackID == trackID }
                    .map(\.tagID)
            )
        case .album:
            break
        }
        tagIDs.formUnion(
            dismissals
                .filter { $0.target == target }
                .map(\.tagID)
        )
        return tagIDs
    }

    private func effectiveTagIDs(
        for target: TagAssignmentTarget
    ) -> Set<TagPreview.ID> {
        switch target {
        case let .track(trackID):
            guard let track = tracks.first(where: { $0.id == trackID }) else {
                return []
            }
            return effectiveTagIDs(for: track)
        case .album:
            return directTagIDs(for: target)
        }
    }

    private func effectiveTagIDs(
        for track: TrackPreview
    ) -> Set<TagPreview.ID> {
        let excludedTagIDs = Set(
            exclusions
                .filter { $0.trackID == track.id }
                .map(\.tagID)
        )
        let inheritedTagIDs = directTagIDs(for: .album(track.albumID))
            .subtracting(excludedTagIDs)
        return directTagIDs(for: .track(track.id))
            .union(inheritedTagIDs)
    }

    private func directTagIDs(
        for target: TagAssignmentTarget
    ) -> Set<TagPreview.ID> {
        Set(
            assignments
                .filter { $0.target == target }
                .map(\.tagID)
        )
    }

    private func candidateComesBefore(
        _ lhs: TagSuggestionCandidate,
        _ rhs: TagSuggestionCandidate
    ) -> Bool {
        if lhs.evidence != rhs.evidence {
            return lhs.evidence.rawValue < rhs.evidence.rawValue
        }
        if lhs.supportCount != rhs.supportCount {
            return lhs.supportCount > rhs.supportCount
        }
        return lhs.tag.displayPath.localizedStandardCompare(rhs.tag.displayPath)
            == .orderedAscending
    }

    private func suggestionComesBefore(
        _ lhs: TagSuggestion,
        _ rhs: TagSuggestion
    ) -> Bool {
        if lhs.evidence != rhs.evidence {
            return lhs.evidence.rawValue < rhs.evidence.rawValue
        }
        if lhs.eligibleTargets.count != rhs.eligibleTargets.count {
            return lhs.eligibleTargets.count > rhs.eligibleTargets.count
        }
        if lhs.supportCount != rhs.supportCount {
            return lhs.supportCount > rhs.supportCount
        }
        return lhs.tag.displayPath.localizedStandardCompare(rhs.tag.displayPath)
            == .orderedAscending
    }

    private func evidenceComesBefore(
        _ lhs: SuggestionEvidence,
        _ rhs: SuggestionEvidence
    ) -> Bool {
        if lhs.kind != rhs.kind {
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
        if lhs.supportCount != rhs.supportCount {
            return lhs.supportCount > rhs.supportCount
        }
        return lhs.reason.localizedStandardCompare(rhs.reason) == .orderedAscending
    }
}

private struct SuggestionEvidence {
    let kind: TagSuggestionEvidence
    let supportCount: Int
    let reason: String
}

private struct TagEvidenceIndex {
    let tracks: [CadenceTagTrack]
    let indexesByTrack: [TrackPreview.ID: Int]
    let indexesByAlbum: [AlbumPreview.ID: Int]
    let albums: [CadenceTagAlbum]
    let packedTagIDs: [Int]
    let orderedIDs: [TagPreview.ID]

    init(
        tracks: [TrackPreview],
        tagIDs: Set<TagPreview.ID>,
        assignments: Set<TagAssignmentPreview>,
        exclusions: Set<TagExclusionPreview>
    ) {
        orderedIDs = Self.orderedTagIDs(tagIDs.union(assignments.map(\.tagID)))
        let codes = Dictionary(uniqueKeysWithValues: orderedIDs.enumerated().map { ($0.element, $0.offset) })
        let byTarget = Dictionary(grouping: assignments, by: \.target).mapValues { Set($0.map(\.tagID)) }
        let excluded = Dictionary(grouping: exclusions, by: \.trackID).mapValues { Set($0.map(\.tagID)) }
        var albumIndexes: [AlbumPreview.ID: Int] = [:]
        var albumArtists: [ArtistPreview.ID] = []
        var albumIDs: [AlbumPreview.ID] = []
        var artists: [ArtistPreview.ID: Int] = [:]
        var trackIndexes: [TrackPreview.ID: Int] = [:]
        var packed: [Int] = []
        self.tracks = tracks.enumerated().map { index, track in
            if trackIndexes[track.id] == nil {
                trackIndexes[track.id] = index
            }
            let album = albumIndexes[track.albumID] ?? albumIndexes.count
            if albumIndexes[track.albumID] == nil {
                albumIndexes[track.albumID] = album
                albumArtists.append(track.artistID)
                albumIDs.append(track.albumID)
            }
            let artist = artists[track.artistID] ?? artists.count
            artists[track.artistID] = artist
            let direct = byTarget[.track(track.id)] ?? []
            let effective = direct.union((byTarget[.album(track.albumID)] ?? []).subtracting(excluded[track.id] ?? []))
            let directStart = packed.count
            packed.append(contentsOf: direct.compactMap { codes[$0] })
            let directCount = packed.count - directStart
            let effectiveStart = packed.count
            packed.append(contentsOf: effective.compactMap { codes[$0] }.sorted())
            return CadenceTagTrack(
                album: album,
                artist: artist,
                direct_start: directStart,
                direct_count: directCount,
                effective_start: effectiveStart,
                effective_count: packed.count - effectiveStart
            )
        }
        albums = zip(albumIDs, albumArtists).map { albumID, artistID in
            let start = packed.count
            packed.append(contentsOf: (byTarget[.album(albumID)] ?? []).compactMap { codes[$0] })
            return CadenceTagAlbum(
                artist: artists[artistID] ?? 0,
                direct_start: start,
                direct_count: packed.count - start
            )
        }
        indexesByTrack = trackIndexes
        indexesByAlbum = albumIndexes
        packedTagIDs = packed
    }

    private static func orderedTagIDs(_ ids: Set<TagPreview.ID>) -> [TagPreview.ID] {
        ids.sorted {
            let result = "Often paired with \($0)".localizedStandardCompare("Often paired with \($1)")
            return result == .orderedSame ? $0 < $1 : result == .orderedAscending
        }
    }

    func evidence(for target: TagAssignmentTarget) -> [TagPreview.ID: [SuggestionEvidence]] {
        guard !packedTagIDs.isEmpty else { return [:] }
        let isTrack: Bool
        var evidence = [CadenceTagEvidence](repeating: CadenceTagEvidence(), count: orderedIDs.count)
        switch target {
        case let .track(id):
            guard let index = indexesByTrack[id] else { return [:] }
            isTrack = true
            cadence_track_tag_evidence(
                tracks, tracks.count, index,
                packedTagIDs, packedTagIDs.count,
                &evidence, orderedIDs.count
            )
        case let .album(id):
            guard let index = indexesByAlbum[id] else { return [:] }
            isTrack = false
            cadence_album_tag_evidence(
                tracks, tracks.count, albums, albums.count, index,
                packedTagIDs, packedTagIDs.count,
                &evidence, orderedIDs.count
            )
        }
        var result: [TagPreview.ID: [SuggestionEvidence]] = [:]
        for (tagID, support) in zip(orderedIDs, evidence) {
            if support.album_tracks > 0 {
                result[tagID, default: []].append(SuggestionEvidence(
                    kind: .album,
                    supportCount: support.album_tracks,
                    reason: isTrack
                        ? "Used by \(support.album_tracks) other tracks on this album"
                        : "Used by \(support.album_tracks) tracks on this album"
                ))
            }
            let artistSupport = isTrack ? support.artist_tracks : support.artist_albums
            if artistSupport > 0 {
                result[tagID, default: []].append(SuggestionEvidence(
                    kind: .artist,
                    supportCount: artistSupport,
                    reason: "Used across \(support.artist_albums) other albums by this artist"
                ))
            }
            if support.paired_tracks > 0 {
                result[tagID, default: []].append(SuggestionEvidence(
                    kind: .cooccurrence,
                    supportCount: support.paired_tracks,
                    reason: "Often paired with \(orderedIDs[support.seed])"
                ))
            }
        }
        return result
    }
}
