/// The stem of a Russian query word, so a prefix search finds its other
/// case and number forms («обсерватория» → «обсерватор» → «обсерватории»).
/// The stem is a prefix of the word, so everything the word found is still found.
enum SearchStem {
    /// Noun and adjective endings, longest first (the tokenizer keeps «й» and «ё»).
    private static let endings = [
        "иями", "ями", "ами", "ией", "ием", "иям", "иях", "ого", "его", "ому", "ему", "ыми", "ими",
        "ам", "ям", "ом", "ем", "ах", "ях", "ов", "ев", "ёв", "ей", "ой", "ий", "ый", "ия", "ие", "ии", "ию",
        "ья", "ье", "ьи", "ью", "ая", "яя", "ое", "ее", "ые", "ую", "юю", "ым", "им", "ых", "их",
        "а", "я", "о", "е", "ы", "и", "у", "ю", "ь", "й",
    ]
    /// Shorter stems match unrelated words («план» would find «платёж» as «пла»).
    private static let minimumLength = 4

    static func stem(_ token: String) -> String {
        guard isRussian(token) else { return token }
        for ending in endings where token.hasSuffix(ending) && token.count - ending.count >= minimumLength {
            return String(token.dropLast(ending.count))
        }
        return token
    }

    /// Every prefix a query word matches, its stem spelled with «е» and with «ё».
    /// The stem is taken with «ё» read as «е», so both spellings of a word give the same
    /// prefixes («календарём» → «календар»). A word rarely has more than one «ё», so each
    /// «е» becomes «ё» on its own; the typed stem is kept too, so a word with two «ё»
    /// still finds its own forms. Short and non-Russian words keep one prefix.
    static func prefixes(_ token: String) -> [String] {
        guard isRussian(token), token.count > minimumLength else { return [stem(token)] }
        let stem = stem(token.replacingOccurrences(of: "ё", with: "е")), typed = Self.stem(token)
        let letters = Array(stem)
        let spellings = [stem] + letters.indices.filter { letters[$0] == "е" }.map { index in
            var spelling = letters
            spelling[index] = "ё"
            return String(spelling)
        }
        return spellings.contains { typed.hasPrefix($0) } ? spellings : spellings + [typed]
    }

    private static func isRussian(_ word: String) -> Bool {
        word.allSatisfy { ("а"..."я").contains($0) || $0 == "ё" }
    }
}
