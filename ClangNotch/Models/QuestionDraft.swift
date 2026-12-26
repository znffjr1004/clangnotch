import Combine

/// What is picked and typed for one question so far. Kept apart from its view, which goes while a
/// permission or an alert is in front.
@MainActor
final class QuestionDraft: ObservableObject {
    /// Picks per question; `custom` stands for the typed answer.
    @Published var picks: [Int: Set<Int>] = [:]
    @Published var customText: [Int: String] = [:]
    @Published var step = 0
    static let custom = -1

    /// A blank field is no answer. In a multiple choice what is typed counts as it is typed, along
    /// with the ticks; a single choice takes it at Return, which moves on.
    func type(_ text: String, in question: Int, multiSelect: Bool) {
        customText[question] = text
        if text.allSatisfy(\.isWhitespace) {
            picks[question]?.remove(Self.custom)
        } else if multiSelect {
            picks[question, default: []].insert(Self.custom)
        }
    }
}

@MainActor
final class QuestionDrafts {
    private var drafts: [WaitingQuestion.ID: QuestionDraft] = [:]

    func draft(for id: WaitingQuestion.ID) -> QuestionDraft {
        if let draft = drafts[id] { return draft }
        let draft = QuestionDraft()
        drafts[id] = draft
        return draft
    }

    func keep(_ ids: [WaitingQuestion.ID]) {
        drafts = drafts.filter { ids.contains($0.key) }
    }
}
