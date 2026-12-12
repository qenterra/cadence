import Foundation

struct CadenceModeLyricProjection: Sendable {
    static let slotCount = 5
    static let activeSlotIndex = 2

    let slots: [LyricLine?]
    let activeLineID: LyricLine.ID?
    let status: LyricTimingStatus

    static func make(
        document: LyricDocument?,
        presentationTime: TimeInterval
    ) -> CadenceModeLyricProjection {
        guard let document else {
            return unavailable(status: .missing)
        }
        let timeline = document.timeline
        guard timeline.status == .synchronized else {
            return unavailable(status: timeline.status)
        }
        let contentLines = timeline.contentLines
        let activeIndex = timeline.activeLineIndex(at: presentationTime)
        let anchorIndex = activeIndex ?? 0
        let slots = (-Self.activeSlotIndex ... Self.activeSlotIndex).map { offset -> LyricLine? in
            let index = anchorIndex + offset
            guard contentLines.indices.contains(index) else {
                return nil
            }
            return contentLines[index]
        }

        return CadenceModeLyricProjection(
            slots: slots,
            activeLineID: activeIndex.map { contentLines[$0].id },
            status: .synchronized
        )
    }

    private static func unavailable(
        status: LyricTimingStatus
    ) -> CadenceModeLyricProjection {
        CadenceModeLyricProjection(
            slots: Array(repeating: nil, count: slotCount),
            activeLineID: nil,
            status: status
        )
    }
}
