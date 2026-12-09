import Testing
@testable import Foreman

/// The editors' save rules (`EditDraft`): only what the user typed is written back.
@Suite struct EditDraftTests {
    /// Runs `commit` and returns what it saved, if anything.
    private func commit(_ draft: inout EditDraft, stored: String) -> String? {
        var saved: String?
        draft.commit(stored: stored) { saved = $0 }
        return saved
    }

    @Test func focusingWithoutTypingNeverWritesAndFollowsExternalChanges() {
        // The review scenario: click into the Spec, an agent rewrites the body over MCP, click another feature.
        var draft = EditDraft("old spec")
        draft.storedValueChanged(to: "agent's spec")
        #expect(draft.text == "agent's spec", "a clean draft adopts the new value even while focused")
        #expect(!draft.isDirty)
        #expect(commit(&draft, stored: "agent's spec") == nil, "nothing to overwrite the agent's change with")

        // Even if the editor still holds a stale stored value when it goes away, a clean draft writes nothing.
        let stale = EditDraft("old spec")
        var copy = stale
        #expect(commit(&copy, stored: "agent's spec") == nil)
    }

    @Test func typingMakesItDirtyAndCommitsOnce() {
        var draft = EditDraft("Title")
        draft.text = "Title 2"
        #expect(draft.isDirty)
        #expect(draft.pendingCommit(stored: "Title") == "Title 2")
        #expect(commit(&draft, stored: "Title") == "Title 2")
        #expect(!draft.isDirty)
        #expect(commit(&draft, stored: "Title") == nil, "blur after a debounce commit doesn't write again")

        // The reload brings the saved value back: still clean, nothing pending.
        draft.storedValueChanged(to: "Title 2")
        #expect(draft.text == "Title 2")
        #expect(!draft.isDirty)
    }

    @Test func typingBackToTheOriginalIsClean() {
        var draft = EditDraft("abc")
        draft.text = "abcd"
        draft.text = "abc"
        #expect(!draft.isDirty)
        #expect(commit(&draft, stored: "abc") == nil)
    }

    @Test func dirtyDraftKeepsUserTextAndWinsOverAConcurrentChange() {
        var draft = EditDraft("v1")
        draft.text = "user's v2"
        draft.storedValueChanged(to: "agent's v2")
        #expect(draft.text == "user's v2", "the user's typing is never replaced under them")
        #expect(draft.isDirty)
        #expect(commit(&draft, stored: "agent's v2") == "user's v2", "last writer wins: the user's edit is saved")
        draft.storedValueChanged(to: "user's v2")
        #expect(!draft.isDirty)

        // Later external changes are followed again once the edit is saved.
        draft.storedValueChanged(to: "v3")
        #expect(draft.text == "v3")
    }

    @Test func dirtyDraftThatMatchesTheStoreBecomesClean() {
        var draft = EditDraft("a")
        draft.text = "b"
        draft.storedValueChanged(to: "b")
        #expect(!draft.isDirty, "someone stored exactly the user's text")
        #expect(commit(&draft, stored: "b") == nil)

        var other = EditDraft("a")
        other.text = "b"
        #expect(commit(&other, stored: "b") == nil, "no write when the store already holds the text")
        #expect(!other.isDirty)
    }

    @Test func normalisedCommitIsAdopted() {
        // The title field trims on save; the reload brings back the trimmed value.
        var draft = EditDraft("Old")
        draft.text = "  New  "
        #expect(commit(&draft, stored: "Old") == "  New  ")
        draft.storedValueChanged(to: "New")
        #expect(draft.text == "New")
        #expect(!draft.isDirty)
    }

    @Test func commitGoesThroughTheClosureTheDraftWasCommittedWith() {
        // Switching features: the old editor commits through its own closure (bound to its feature), not the new one's.
        var saves: [(feature: Int, text: String)] = []
        var oldEditor = EditDraft("A's spec")
        oldEditor.text = "A's spec, edited"
        let saveToA: (String) -> Void = { saves.append((1, $0)) }
        oldEditor.commit(stored: "A's spec", save: saveToA)
        let newEditor = EditDraft("B's spec")
        #expect(!newEditor.isDirty)
        #expect(saves.map(\.feature) == [1])
        #expect(saves.map(\.text) == ["A's spec, edited"])
    }
}
