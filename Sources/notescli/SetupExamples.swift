import Foundation
import Observation

enum ExampleSetting { case disk, folder, login, accessibility }

// A switch in a picture must never become evidence of a macOS permission.
// Only SetupOperations can confirm access. This object has no system actions.
@MainActor @Observable
final class PermissionExample {
    var enabledInExample = false
    var picker = false
    var showMissing = false
    var helpOpen = false

    func toggleExample() { enabledInExample.toggle() }
    func addExampleApp() { picker = true; showMissing = true; enabledInExample = false }
    func pickExampleApp() { picker = false; showMissing = false }
    func toggleMissing() {
        showMissing.toggle()
        picker = false
        enabledInExample = false
        helpOpen = false
    }
}

struct ExampleNote: Identifiable {
    let id: Int
    let title: String
    let folder: String
    let date: String
    let intro: String
    let detail: String
    let heading: String
    let list: [String]
    let tail: String
    func matches(_ query: String) -> Bool {
        let words = ([title, folder, intro, detail, heading, tail] + list).joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { words.localizedStandardContains(String($0)) }
    }
    static let examples: [ExampleNote] = [
        .init(id: 0, title: "Weekend hike", folder: "Trips", date: "Friday at 4:15 PM",
              intro: "Meet at the north trailhead at 6:30. Take the ridge trail up and follow the lake back to the car.",
              detail: "", heading: "Before we leave", list: ["Download the trail map", "Pack lunch for two", "Fill both water bottles"],
              tail: "Bring the little camera. The sun hits the far peaks first."),
        .init(id: 1, title: "Lemon pasta", folder: "Recipes", date: "Thursday at 7:20 PM",
              intro: "Two bowls, one pot. Save a mug of pasta water before draining the spaghetti.",
              detail: "Zest the lemon into the butter while it melts. Turn off the heat, then toss in the hot pasta, a splash of water and the cheese. Squeeze in half the lemon at the very end.",
              heading: "At the market", list: ["One unwaxed lemon", "200 g spaghetti", "A small wedge of Parmesan", "Fresh basil"],
              tail: "Next time, toast a handful of breadcrumbs with the zest."),
        .init(id: 2, title: "Kyoto in spring", folder: "Trips", date: "Monday at 9:10 AM",
              intro: "Four days with a home base near the river. Leave the evenings open for walks along the Kamo.",
              detail: "First morning: walk up to Kiyomizu-dera before breakfast. Take the little streets back and look for the pottery studio with the blue door.",
              heading: "Reservations", list: ["Book the house in Higashiyama", "Reserve seats on the morning train", "Ask about the tea workshop"],
              tail: "Take a roll of black and white film for the bamboo grove.")
    ]
}
