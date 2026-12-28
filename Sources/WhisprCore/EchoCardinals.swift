import Foundation

/// A finite vocabulary keeps two adjacent cardinals separate unless their
/// combined spelling is itself a cardinal. Other report metrics use raw words.
enum EchoCardinals {
    // Cardinal case forms only. Ordinals such as “пятого” stay ordinary words.
    private static let russianParts: [String: String] = {
        let forms = [
            "ноль нуль ноля нуля нолю нулю нолем нулем ноле нуле",
            "один одна одно одного одной одному одним одну одном одною",
            "два две двух двум двумя", "три трех трем тремя", "четыре четырех четырем четырьмя",
            "пять пяти пятью", "шесть шести шестью", "семь семи семью", "восемь восьми восемью восьмью",
            "девять девяти девятью", "десять десяти десятью",
            "одиннадцать одиннадцати одиннадцатью", "двенадцать двенадцати двенадцатью",
            "тринадцать тринадцати тринадцатью", "четырнадцать четырнадцати четырнадцатью",
            "пятнадцать пятнадцати пятнадцатью", "шестнадцать шестнадцати шестнадцатью",
            "семнадцать семнадцати семнадцатью", "восемнадцать восемнадцати восемнадцатью",
            "девятнадцать девятнадцати девятнадцатью", "двадцать двадцати двадцатью",
            "тридцать тридцати тридцатью", "сорок сорока",
            "пятьдесят пятидесяти пятьюдесятью", "шестьдесят шестидесяти шестьюдесятью",
            "семьдесят семидесяти семьюдесятью", "восемьдесят восьмидесяти восемьюдесятью восьмьюдесятью",
            "девяносто девяноста", "сто ста", "двести двухсот двумстам двумястами двухстах",
            "триста трехсот тремстам тремястами трехстах", "четыреста четырехсот четыремстам четырьмястами четырехстах",
            "пятьсот пятисот пятистам пятьюстами пятистах", "шестьсот шестисот шестистам шестьюстами шестистах",
            "семьсот семисот семистам семьюстами семистах", "восемьсот восьмисот восьмистам восемьюстами восьмьюстами восьмистах",
            "девятьсот девятисот девятистам девятьюстами девятистах",
            "тысяча тысячу тысячей тысячью тысяче тысячи тысяч тысячам тысячами тысячах"
        ]
        var parts: [String: String] = [:]
        for row in forms {
            let words = row.components(separatedBy: " ")
            for word in words { parts[word] = words[0] }
        }
        return parts
    }()

    private static let spellings: [String: String] = {
        var entries: [String: String] = [:]
        let formatter = NumberFormatter()
        formatter.numberStyle = .spellOut
        for language in ["ru", "en"] {
            formatter.locale = Locale(identifier: language)
            for number in 0...9999 {
                guard let formatted = formatter.string(from: NSNumber(value: number)) else { continue }
                let name = spelling(formatted)
                var variants = [name]
                if language == "ru" {
                    if name.hasPrefix("один тысяча") {
                        variants.append(String(name.dropFirst("один ".count)))
                    }
                } else {
                    // English permits “and” before a final group below one hundred.
                    if number >= 100 && number % 100 != 0 {
                        let scale = number % 1000 < 100 && number >= 1000 ? "thousand " : "hundred "
                        variants.append(name.replacingOccurrences(of: scale, with: scale + "and "))
                    }
                    variants += variants.filter { $0.hasPrefix("one hundred") || $0.hasPrefix("one thousand") }
                        .map { "a " + $0.dropFirst(4) }
                }
                for variant in variants { entries[variant] = String(number) }
            }
        }
        return entries
    }()

    private static func spelling(_ word: String) -> String {
        let text = EchoScoring.normalizedSpelling(word)
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "‑", with: " ")
            .filter { $0.isLetter || $0.isNumber || $0 == " " }
        return text.split(separator: " ").map { russianParts[String($0)] ?? String($0) }.joined(separator: " ")
    }

    private static func literalToken(_ word: String) -> String {
        guard word.contains(where: \.isNumber) else { return CallQuality.tokens(word).joined() }
        // Strip surrounding prose punctuation without changing the numeric literal.
        let text = EchoScoring.normalizedSpelling(word).trimmingCharacters(in: .whitespacesAndNewlines)
        var token = text.drop { "«“‘\"'([{".contains($0) }
        while let last = token.last, "»”’\"')]}.,;:!?…".contains(last) {
            token.removeLast()
        }
        return String(token)
    }

    struct Group {
        let text: String
        let indices: Range<Int>
    }

    static func groups(_ words: [String], canJoin: (Int, Int, String) -> Bool = { _, _, _ in true }) -> [Group] {
        let pieces = words.map(spelling)
        var groups: [Group] = []
        var start = 0
        while start < words.count {
            var end = start + 1
            var token = literalToken(words[start])
            var phrase = ""
            // Longest supported form: “nine thousand nine hundred and ninety nine”.
            for i in start..<min(start + 7, words.count) {
                guard !pieces[i].isEmpty else { break }
                phrase += (i == start ? "" : " ") + pieces[i]
                if let digits = spellings[phrase], i == start || canJoin(start, i, digits) {
                    token = digits
                    end = i + 1
                }
            }
            if !token.isEmpty { groups.append(Group(text: token, indices: start..<end)) }
            start = end
        }
        return groups
    }
}
