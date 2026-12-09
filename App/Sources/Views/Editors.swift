import SwiftUI

/// A text field over a stored value: edits stay local until Return, focus loss, a 1 s pause or disappearing, and only
/// what the user typed is ever written back (`EditDraft`). Until the user types, it follows the stored value even
/// while focused (e.g. a Claude session renamed the feature).
///
/// `onCommit` is captured when the view is built, so the caller's closure decides which record a commit goes to. The
/// detail view is keyed by feature id: switching features tears this view down, and its `onDisappear` commit goes
/// through the old feature's closure, never the newly selected one's.
struct CommittingTextField: View {
    let text: String
    let prompt: String
    let onCommit: (String) -> Void

    @State private var draft: EditDraft
    @FocusState private var isFocused: Bool

    init(text: String, prompt: String, onCommit: @escaping (String) -> Void) {
        self.text = text
        self.prompt = prompt
        self.onCommit = onCommit
        // One-time seed: later stored values arrive through `onChange(of: text)`.
        _draft = State(initialValue: EditDraft(text))
    }

    var body: some View {
        TextField(prompt, text: $draft.text)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onSubmit(commit)
            .onAppear { draft.storedValueChanged(to: text) }
            .onChange(of: text) { _, new in draft.storedValueChanged(to: new) }
            .onChange(of: isFocused) { _, focused in if !focused { commit() } }
            .task(id: draft.text) {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { commit() }
            }
            .onDisappear(perform: commit)
    }

    private func commit() {
        draft.commit(stored: text, save: onCommit)
    }
}

/// A form section of markdown with an Edit/Preview toggle in its header. Same saving rules as `CommittingTextField`.
struct MarkdownEditor: View {
    let title: String
    let text: String
    let placeholder: String
    let onCommit: (String) -> Void

    @State private var draft: EditDraft
    @State private var isEditing = false
    @FocusState private var isFocused: Bool

    init(title: String, text: String, placeholder: String, onCommit: @escaping (String) -> Void) {
        self.title = title
        self.text = text
        self.placeholder = placeholder
        self.onCommit = onCommit
        // One-time seed: later stored values arrive through `onChange(of: text)`.
        _draft = State(initialValue: EditDraft(text))
    }

    var body: some View {
        Section {
            content
        } header: {
            HStack {
                Text(title)
                Spacer()
                Picker("Mode", selection: $isEditing) {
                    Text("Preview").tag(false)
                    Text("Edit").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isEditing {
                TextEditor(text: $draft.text)
                    .font(.body.monospaced())
                    .focused($isFocused)
                    .frame(minHeight: 120)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(.background, in: .rect(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            } else if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(placeholder)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .onTapGesture(count: 2) { isEditing = true }
            } else {
                MarkdownPreview(markdown: draft.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .onAppear { draft.storedValueChanged(to: text) }
        .onChange(of: text) { _, new in draft.storedValueChanged(to: new) }
        .onChange(of: isFocused) { _, focused in if !focused { commit() } }
        .onChange(of: isEditing) { _, editing in
            if editing { isFocused = true } else { commit() }
        }
        .task(id: draft.text) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { commit() }
        }
        .onDisappear(perform: commit)
    }

    private func commit() {
        draft.commit(stored: text, save: onCommit)
    }
}

/// A light markdown renderer: headings, bullet and checkbox lists, and paragraphs with inline markdown.
struct MarkdownPreview: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(MarkdownBlock.parse(markdown)) { block in
                MarkdownBlockView(block: block)
            }
        }
    }
}

struct MarkdownBlock: Identifiable, Equatable {
    enum Kind: Equatable {
        case heading(level: Int)
        case bullet(checked: Bool?)
        case paragraph
    }

    /// Position in the document. Blocks carry no state, so position identity is enough.
    var id: Int
    var kind: Kind
    var text: String

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []

        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(MarkdownBlock(id: blocks.count, kind: .paragraph, text: paragraph.joined(separator: "\n")))
            paragraph = []
        }

        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
            } else if let hashes = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"), line[hashes] == " " {
                flush()
                let level = line.distance(from: line.startIndex, to: hashes)
                blocks.append(MarkdownBlock(id: blocks.count, kind: .heading(level: level), text: String(line[hashes...]).trimmingCharacters(in: .whitespaces)))
            } else if let item = bullet(line) {
                flush()
                blocks.append(MarkdownBlock(id: blocks.count, kind: .bullet(checked: item.checked), text: item.text))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func bullet(_ line: String) -> (checked: Bool?, text: String)? {
        guard line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") else { return nil }
        let rest = String(line.dropFirst(2))
        if rest.hasPrefix("[ ] ") { return (false, String(rest.dropFirst(4))) }
        if rest.lowercased().hasPrefix("[x] ") { return (true, String(rest.dropFirst(4))) }
        return (nil, rest)
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch block.kind {
            case .heading(let level):
                Text(inline(block.text))
                    .font(level <= 1 ? .title3.bold() : .headline)
            case .bullet(let checked):
                if let checked {
                    Image(systemName: checked ? "checkmark.square" : "square")
                        .foregroundStyle(.secondary)
                } else {
                    Text("•")
                        .foregroundStyle(.secondary)
                }
                Text(inline(block.text))
            case .paragraph:
                Text(inline(block.text))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
