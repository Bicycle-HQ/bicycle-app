import Foundation

/// A default board name like "Cosmic Otter"; the namer may replace it unless the person typed one.
public enum BoardFunName {

    static let adjectives = [
        "Cosmic", "Velvet", "Sleepy", "Brave", "Fuzzy", "Lucky", "Quiet", "Sunny",
        "Swift", "Gentle", "Clever", "Jolly", "Misty", "Nimble", "Rusty", "Silver",
        "Golden", "Bouncy", "Curious", "Dapper", "Electric", "Frosty", "Hidden", "Mellow",
    ]

    static let nouns = [
        "Otter", "Comet", "Falcon", "Maple", "Pebble", "Lantern", "Panda", "Nebula",
        "Walrus", "Cactus", "Harbor", "Meadow", "Quokka", "Pretzel", "Rocket", "Teapot",
        "Badger", "Orchid", "Puffin", "Glacier", "Moose", "Biscuit", "Koala", "Volcano",
    ]

    public static func make(avoiding taken: some Sequence<String> = [String](),
                            using generator: inout some RandomNumberGenerator) -> String {
        let used = Set(taken)
        for _ in 0..<32 {
            let name = "\(adjectives.randomElement(using: &generator)!) \(nouns.randomElement(using: &generator)!)"
            if !used.contains(name) { return name }
        }
        let unused = adjectives.flatMap { adjective in nouns.map { "\(adjective) \($0)" } }
            .filter { !used.contains($0) }
        if let name = unused.randomElement(using: &generator) { return name }
        return "\(adjectives.randomElement(using: &generator)!) \(nouns.randomElement(using: &generator)!)"
    }

    public static func make(avoiding taken: some Sequence<String> = [String]()) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(avoiding: taken, using: &generator)
    }

    public static func isFunName(_ name: String) -> Bool {
        let words = name.split(separator: " ").map(String.init)
        return words.count == 2 && adjectives.contains(words[0]) && nouns.contains(words[1])
    }
}
