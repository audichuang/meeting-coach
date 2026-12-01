/// How many of each kind of material a meeting has; only non-zero kinds are shown.
struct MaterialsSummary: Equatable {
    enum Kind: String, CaseIterable, Hashable {
        case highlights, photos, paperNotes, documents
    }

    var highlights = 0
    var photos = 0
    var paperNotes = 0
    var documents = 0

    func count(_ kind: Kind) -> Int {
        switch kind {
        case .highlights: return highlights
        case .photos: return photos
        case .paperNotes: return paperNotes
        case .documents: return documents
        }
    }

    var entries: [(kind: Kind, count: Int)] {
        Kind.allCases.compactMap { kind in count(kind) > 0 ? (kind, count(kind)) : nil }
    }
}
