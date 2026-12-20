import Foundation

extension Array where Element: Identifiable & Equatable, Element.ID == UUID {
    @discardableResult
    mutating func replaceElement(id: UUID, with replacement: Element) -> Bool {
        guard let index = firstIndex(where: { $0.id == id }), self[index] != replacement else {
            return false
        }
        self[index] = replacement
        return true
    }

    @discardableResult
    mutating func upsert(
        _ element: Element,
        sortedBy areInIncreasingOrder: (Element, Element) -> Bool
    ) -> Bool {
        let before = self
        if let index = firstIndex(where: { $0.id == element.id }) {
            self[index] = element
        } else {
            append(element)
        }
        sort(by: areInIncreasingOrder)
        return self != before
    }
}

extension [LibraryTrackProjection] {
    @discardableResult
    mutating func replaceMatchingTracks(from replacements: [UUID: Element]) -> Bool {
        var changed = false
        for index in indices {
            guard let replacement = replacements[self[index].id], replacement != self[index] else { continue }
            self[index] = replacement
            changed = true
        }
        return changed
    }
}
