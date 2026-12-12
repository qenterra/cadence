import Foundation
import QenTerraFoundation

struct ProductionSmartCollectionIndex: Sendable {
    let tracks: [LibraryTrackProjection]
    let effectiveTagIDsByTrackID: [UUID: Set<UUID>]
    let tagsByID: [UUID: LibraryTagProjection]
}

struct ProductionSmartCollectionCandidate: Sendable {
    let id: UUID
    let artist: String
    let album: String
    let year: Int?
    let codec: String
    let isFavorite: Bool
    let effectiveTagIDs: Set<UUID>
}

struct ProductionSmartCollectionEvaluation: Sendable {
    let orderedTrackIDs: [UUID]
    let totalDuration: TimeInterval

    var count: Int {
        orderedTrackIDs.count
    }
}

struct ProductionSmartCollectionResultPage: Sendable {
    let items: [LibraryTrackProjection]
    let nextOffset: Int?
}

struct ProductionSmartCollectionRuleData: Sendable {
    let options: SmartCollectionRuleOptions
    let tags: [LibraryTagProjection]

    static let empty = ProductionSmartCollectionRuleData(
        options: .empty,
        tags: []
    )
}

struct ProductionSmartCollectionEvaluator: Sendable {
    func evaluate(
        root: SmartCollectionRuleGroup,
        index: ProductionSmartCollectionIndex
    ) -> [LibraryTrackProjection] {
        let candidates = index.tracks.map { track in
            ProductionSmartCollectionCandidate(
                id: track.id,
                artist: track.artist,
                album: track.album,
                year: track.year,
                codec: track.codec,
                isFavorite: track.isFavorite,
                effectiveTagIDs: index.effectiveTagIDsByTrackID[track.id] ?? []
            )
        }
        let matchingIDs = Set(
            evaluateIDs(
                root: root,
                candidates: candidates,
                tagsByID: index.tagsByID
            )
        )
        return index.tracks.filter { matchingIDs.contains($0.id) }
    }

    func evaluateIDs(
        root: SmartCollectionRuleGroup,
        candidates: [ProductionSmartCollectionCandidate],
        tagsByID: [UUID: LibraryTagProjection]
    ) -> [UUID] {
        guard !root.children.isEmpty else {
            return candidates.map(\.id)
        }
        var program = SmartCollectionProgram(tagsByID: tagsByID)
        program.append(root)
        let tracks = candidates.map { program.track($0) }
        var mask = [UInt8](repeating: 0, count: tracks.count)
        cadence_filter_rules(
            tracks, tracks.count,
            program.rules, program.rules.count,
            program.text, program.text.count,
            program.tags, program.tags.count,
            &mask
        )
        return zip(candidates, mask).compactMap { candidate, match in match == 0 ? nil : candidate.id }
    }
}

private struct SmartCollectionProgram {
    enum Operation: UInt8 {
        case never
        case textEquals
        case textContains
        case yearEquals
        case yearGreaterThan
        case yearLessThan
        case yearBetween
        case favorite
        case tags
        case all
        case any
    }

    let tagsByID: [UUID: LibraryTagProjection]
    private var tagKeys: [UUID: UInt64] = [:]
    private var textSpans: [String: CadenceRuleSpan] = [:]
    private var needsArtist = false
    private var needsAlbum = false
    private var needsFormat = false
    private var needsTags = false

    private(set) var rules: [CadenceRule] = []
    private(set) var text: [UInt8] = []
    private(set) var tags: [UInt64] = []

    init(tagsByID: [UUID: LibraryTagProjection]) {
        self.tagsByID = tagsByID
    }

    mutating func track(_ candidate: ProductionSmartCollectionCandidate) -> CadenceRuleTrack {
        let artist = needsArtist ? textSpan(candidate.artist) : CadenceRuleSpan()
        let album = needsAlbum ? textSpan(candidate.album) : CadenceRuleSpan()
        let format = needsFormat ? textSpan(candidate.codec) : CadenceRuleSpan()
        let tagSpan = needsTags ? appendTags(candidate.effectiveTagIDs) : CadenceRuleSpan()
        return CadenceRuleTrack(
            artist: artist,
            album: album,
            format: format,
            tags: tagSpan,
            year: Int64(candidate.year ?? 0),
            favorite: candidate.isFavorite
        )
    }

    mutating func append(_ group: SmartCollectionRuleGroup) {
        for child in group.children {
            switch child {
            case let .group(group): append(group)
            case let .condition(condition): append(condition)
            }
        }
        emit(group.combinator == .all ? .all : .any, lower: Int64(group.children.count))
    }

    private mutating func append(_ condition: SmartCollectionRuleCondition) {
        switch condition.field {
        case .artist, .album, .format:
            if appendText(condition) { return }
        case .year:
            if appendYear(condition) { return }
        case .favorite:
            if condition.operator == .is, case let .boolean(value) = condition.value {
                emit(.favorite, lower: value ? 1 : 0, negated: condition.isNegated)
                return
            }
        case .tag:
            if appendTag(condition) { return }
        case .rating:
            emit(.never)
            return
        }
        emit(.never, negated: condition.isNegated)
    }

    private mutating func appendText(_ condition: SmartCollectionRuleCondition) -> Bool {
        guard case let .text(value) = condition.value,
              condition.operator == .is || condition.operator == .contains else {
            return false
        }
        let field: UInt8
        switch condition.field {
        case .artist:
            needsArtist = true
            field = 0
        case .album:
            needsAlbum = true
            field = 1
        default:
            needsFormat = true
            field = 2
        }
        let span = textSpan(value)
        emit(
            condition.operator == .is ? .textEquals : .textContains,
            field: field,
            span: span,
            negated: condition.isNegated
        )
        return true
    }

    private mutating func appendYear(_ condition: SmartCollectionRuleCondition) -> Bool {
        let negated = condition.isNegated
        switch (condition.operator, condition.value) {
        case let (.is, .integer(value?)):
            emit(.yearEquals, lower: Int64(value), negated: negated)
        case let (.greaterThan, .integer(value?)):
            emit(.yearGreaterThan, lower: Int64(value), negated: negated)
        case let (.lessThan, .integer(value?)):
            emit(.yearLessThan, lower: Int64(value), negated: negated)
        case let (.between, .integerRange(first?, second?)):
            emit(.yearBetween, lower: Int64(min(first, second)), upper: Int64(max(first, second)), negated: negated)
        default:
            return false
        }
        return true
    }

    private mutating func appendTag(_ condition: SmartCollectionRuleCondition) -> Bool {
        guard condition.operator == .is,
              case let .tag(rawID?, scope) = condition.value,
              let id = UUID(uuidString: rawID) else {
            return false
        }
        let ids: Set<UUID>
        switch scope {
        case .exact:
            ids = [id]
        case .includeSubtags:
            if let target = tagsByID[id] {
                let prefix = pathComponents(target.displayPath)
                ids = Set(tagsByID.values.filter {
                    pathComponents($0.displayPath).starts(with: prefix)
                }.map(\.id))
            } else {
                ids = []
            }
        }
        needsTags = true
        let span = appendTags(ids)
        emit(.tags, span: span, negated: condition.isNegated)
        return true
    }

    private mutating func emit(
        _ operation: Operation,
        field: UInt8 = 0,
        span: CadenceRuleSpan = CadenceRuleSpan(),
        lower: Int64 = 0,
        upper: Int64 = 0,
        negated: Bool = false
    ) {
        rules.append(CadenceRule(
            operation: operation.rawValue,
            field: field,
            negated: negated,
            span: span,
            lower: lower,
            upper: upper
        ))
    }

    private mutating func textSpan(_ value: String) -> CadenceRuleSpan {
        if let existing = textSpans[value] {
            return existing
        }
        let normalized = SearchNormalizer.normalize(value).precomposedStringWithCanonicalMapping
        let span = CadenceRuleSpan(start: text.count, length: normalized.utf8.count)
        text.append(contentsOf: normalized.utf8)
        textSpans[value] = span
        return span
    }

    private mutating func appendTags(_ ids: Set<UUID>) -> CadenceRuleSpan {
        let codes = ids.map { id in
            let code = tagKeys[id] ?? UInt64(tagKeys.count)
            tagKeys[id] = code
            return code
        }.sorted()
        let span = CadenceRuleSpan(start: tags.count, length: codes.count)
        tags.append(contentsOf: codes)
        return span
    }

    private func pathComponents(_ path: String) -> [String] {
        path.split(separator: "/").map { SearchNormalizer.normalize(String($0)) }
    }
}
