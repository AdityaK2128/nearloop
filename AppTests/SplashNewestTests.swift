import Foundation

/// The newest model on Splash's list, shown at the top of Discover while it is new.
enum SplashNewestTests {
    static func variant(_ name: String, _ repository: String) -> Splash.Suggestion {
        Splash.Suggestion(id: repository + ":Q4", name: name, memoryGB: 8, downloadGB: 5, about: "")
    }
    static let day = 86_400.0
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let list = [variant("Top", "a/Top-GGUF"), variant("Older", "b/Older-GGUF"), variant("Newer", "c/Newer-GGUF"),
                       variant("Newer", "d/Newer-MLX"), variant("Big", "e/Big-GGUF")]

    static let all: [Test] = [
        Test(name: "splash newest: the most recent model after the top pick, dated by its first repository") {
            let groups = SplashNewest.groups(list)
            try expectEqual(groups.map(\.name), ["Top", "Older", "Newer", "Big"], "grouped in Splash's order")
            let created = ["a/Top-GGUF": now - 1 * day, "b/Older-GGUF": now - 20 * day, "c/Newer-GGUF": now - 9 * day,
                           "d/Newer-MLX": now - 3 * day, "e/Big-GGUF": now - 2 * day]
            let newest = SplashNewest.newest(groups, created: created, now: now) { $0.first?.name != "Big" }
            try expectEqual(newest?.name, "Newer", "the top pick and what doesn't fit are left out")
            try expectEqual(newest?.appeared, now - 9 * day, "dated by its earliest repository")
        },
        Test(name: "splash newest: nothing once it is over 30 days old, or without dates from the Hub") {
            let groups = SplashNewest.groups(list)
            let old = ["b/Older-GGUF": now - 31 * day, "c/Newer-GGUF": now - 40 * day]
            try expect(SplashNewest.newest(groups, created: old, now: now) { _ in true } == nil, "too old")
            try expect(SplashNewest.newest(groups, created: [:], now: now) { _ in true } == nil, "offline")
            try expect(SplashNewest.newest(Array(groups.prefix(1)), created: ["a/Top-GGUF": now], now: now) { _ in true } == nil, "only the top pick")
        },
        Test(name: "splash newest: its age in words") {
            try expectEqual(SplashNewestSection.age(now, now: now), "today", "today")
            try expectEqual(SplashNewestSection.age(now - day, now: now), "yesterday", "yesterday")
            try expectEqual(SplashNewestSection.age(now - 10 * day, now: now), "10 days ago", "days")
        },
    ]
}
