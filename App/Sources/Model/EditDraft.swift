/// The local copy of a stored text value that an editor shows while the user types.
///
/// `base` is the stored value the draft last took on. The draft is dirty only when the user changed `text` away from
/// it, so focusing a field without typing never writes anything back.
/// - While clean, it follows the stored value, focused or not (a Claude session edited the spec over MCP).
/// - While dirty, it keeps the user's text even if the stored value changes underneath, and `pendingCommit` still
///   returns it: the user's edit is the last write and wins.
struct EditDraft: Equatable {
    /// What the editor shows. The editor's binding writes here.
    var text: String
    /// The stored value `text` started from.
    private(set) var base: String

    init(_ stored: String) {
        text = stored
        base = stored
    }

    /// The user has typed something that isn't saved yet.
    var isDirty: Bool { text != base }

    /// The stored value changed (a reload after any write, ours or another process's).
    /// A clean draft adopts it; a dirty one keeps the user's text, unless the store now holds exactly that text.
    mutating func storedValueChanged(to stored: String) {
        guard !isDirty || text == stored else { return }
        text = stored
        base = stored
    }

    /// The text to save, if any: only a dirty draft, and only when the store doesn't already hold it.
    func pendingCommit(stored: String) -> String? {
        isDirty && text != stored ? text : nil
    }

    /// Records that `pendingCommit`'s text was handed to the store. The reload that follows brings the stored value
    /// (possibly normalised, e.g. a trimmed title), which the now-clean draft adopts.
    mutating func didCommit() {
        base = text
    }

    /// Commits through `save` if there is something to commit. Returns whether it did.
    @discardableResult
    mutating func commit(stored: String, save: (String) -> Void) -> Bool {
        guard let value = pendingCommit(stored: stored) else {
            // Dirty but already stored (someone saved the same text): nothing to write, and nothing left unsaved.
            if isDirty { base = text }
            return false
        }
        save(value)
        didCommit()
        return true
    }
}
