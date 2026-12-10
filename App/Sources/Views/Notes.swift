import ForemanStore
import SwiftUI

/// Notes oldest first, newest at the bottom.
struct NotesTimeline: View {
    let notes: [Note]
    /// A done or dropped feature's questions aren't offered for answering.
    var isClosed = false
    let onAnswer: (_ questionId: Int64, _ text: String) -> Void
    let onMarkAnswered: (_ questionId: Int64) -> Void

    var body: some View {
        if notes.isEmpty {
            Text("No notes yet.")
                .foregroundStyle(.secondary)
        } else {
            let answered = Set(notes.compactMap(\.replyTo))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(notes, id: \.id) { note in
                    NoteRow(note: note)
                    if note.kind == .question, !isClosed, let id = note.id, !answered.contains(id) {
                        AnswerField(onSend: { onAnswer(id, $0) }, onMarkAnswered: { onMarkAnswered(id) })
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct NoteRow: View {
    let note: Note

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(iconColor)
                .frame(width: 18)
                .accessibilityLabel(note.kind.rawValue)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(authorLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(note.isFromClaude ? Theme.claudeAccent : .secondary)
                    if note.kind == .question {
                        Text("Question")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .background(Theme.question, in: .capsule)
                    }
                    if note.replyTo != nil {
                        Text("Answer")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(note.createdAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .help(note.createdAt.formatted(date: .abbreviated, time: .standard))
                }
                Text(note.body)
                    .font(note.kind == .status ? .callout : .body)
                    .foregroundStyle(note.kind == .status ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .background(background, in: .rect(cornerRadius: 8))
        .overlay {
            if note.kind == .question {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.questionBorder, lineWidth: 1.5)
            }
        }
    }

    private var background: Color {
        note.isFromClaude ? Theme.claudeNoteBackground : Theme.humanNoteBackground
    }

    private var authorLabel: String {
        if note.author.hasPrefix("claude:") { return "Claude · \(note.author.dropFirst("claude:".count))" }
        switch note.author {
        case "claude": return "Claude"
        case "user": return "You"
        case "foreman": return "Foreman"
        default: return note.author
        }
    }

    private var symbol: String {
        switch note.kind {
        case .note: "text.bubble"
        case .progress: "chart.line.uptrend.xyaxis"
        case .question: "questionmark.bubble.fill"
        case .status: "arrow.right.circle"
        }
    }

    private var iconColor: Color {
        switch note.kind {
        case .question: Theme.question
        default: note.isFromClaude ? Theme.claudeAccent : .secondary
        }
    }
}

/// "Answer" under an unanswered question: opens a field whose text goes to the session.
private struct AnswerField: View {
    let onSend: (String) -> Void
    let onMarkAnswered: () -> Void
    @State private var isOpen = false
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isOpen {
                TextField("Your answer…", text: $text, axis: .vertical)
                    .labelsHidden()
                    .lineLimit(1...8)
                    .focused($focused)
                    .onSubmit(send)
            }
            HStack(spacing: 8) {
                if isOpen {
                    Button("Send", systemImage: "paperplane.fill", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(trimmed.isEmpty)
                        .help("Save the answer and type it into the session")
                    Button("Cancel") { isOpen = false }
                        .buttonStyle(.bordered)
                } else {
                    Button("Answer", systemImage: "arrowshape.turn.up.left") {
                        isOpen = true
                        focused = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
                Button("Mark Answered", action: onMarkAnswered)
                    .buttonStyle(.link)
                    .font(.callout)
                    .help("You already dealt with it, e.g. in the terminal: nothing is sent")
            }
        }
        .padding(.leading, 34)
    }

    private func send() {
        guard !trimmed.isEmpty else { return }
        onSend(trimmed)
        isOpen = false
        text = ""
    }
}

/// A one-line field that posts a note on Return.
struct AddNoteField: View {
    let onAdd: (String) -> Void
    @State private var text = ""

    var body: some View {
        HStack {
            TextField("Add a note…", text: $text, axis: .vertical)
                .lineLimit(1...5)
                .onSubmit(submit)
            Button("Add", action: submit)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func submit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAdd(trimmed)
        text = ""
    }
}
