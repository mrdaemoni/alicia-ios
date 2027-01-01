import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ReadingIntakeView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @State private var importBusy = false
    @State private var readingID: String?
    @State private var showOriginal = false
    @State private var localError = ""
    private enum Field: Hashable { case title, author, question, text }
    @FocusState private var writing: Field?

    private var drafts: ReadingDraftStore { store.readingDrafts }
    private var locked: Bool { drafts.envelope.pending != nil || store.readingSending || importBusy || drafts.loadFailed }
    private var selected: ReadingPass? {
        guard let readingID else { return nil }
        return store.selectedReading?.id == readingID ? store.selectedReading : store.readingShelf.first { $0.id == readingID }
    }
    private func field(_ key: WritableKeyPath<ReadingSubmission, String>) -> Binding<String> {
        Binding(get: { drafts.envelope.draft[keyPath: key] }, set: { value in
            var draft = drafts.envelope.draft
            draft[keyPath: key] = value
            drafts.update(draft)
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    InkKicker(text: "Read with Alicia")
                    Text(readingID == nil ? "Add a reading" : (selected?.title ?? "Your reading"))
                        .font(.system(size: 25, design: .serif)).lineLimit(2)
                }
                Spacer()
                InkCloseButton { dismiss() }.accessibilityIdentifier("reading.close")
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if readingID != nil { detail } else { form; shelf }
                }.padding(20)
            }.scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(Theme.ink)
        .background(Theme.backdrop.ignoresSafeArea())
        .fontDesign(.serif)
        .safeAreaInset(edge: .bottom) {
            if writing != nil {
                HStack { Spacer(); Button("Done writing") { writing = nil }.buttonStyle(.inkQuiet) }
                    .padding(.horizontal, 20).padding(.vertical, 8).background(Theme.paper)
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.plainText, UTType(filenameExtension: "md") ?? .plainText],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { localError = error.localizedDescription }
            case .success(let urls): if let url = urls.first { importFile(url) }
            }
        }
        .task {
            let pending = drafts.envelope.pending?.id
            await store.refreshReadings()
            if let pending, store.selectedReading?.id == pending { readingID = pending }
        }
        .task(id: (readingID ?? "") + ":" + (selected?.status ?? "") + String(describing: scenePhase)) {
            guard scenePhase == .active, let id = readingID else { return }
            await store.refreshReading(id)
            while !Task.isCancelled, selected?.isWorking == true {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard scenePhase == .active else { return }
                await store.refreshReading(id)
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bring a complete text to think through together. The original will be kept in Short reads.")
                .font(.subheadline).foregroundStyle(Theme.inkSoft)
            Group {
            TextField("Title", text: field(\.title)).font(.system(size: 20, design: .serif))
                .focused($writing, equals: .title)
                .accessibilityIdentifier("reading.title")
            TextField("Author · optional", text: field(\.author))
                .focused($writing, equals: .author)
                .accessibilityIdentifier("reading.author")
            TextField("What would you like Alicia to think about? · optional", text: field(\.question), axis: .vertical)
                .focused($writing, equals: .question)
                .lineLimit(2...5).accessibilityIdentifier("reading.question")
            Divider()
            HStack {
                Text("The complete text").font(.subheadline)
                Spacer()
                Button("Import a text file") { writing = nil; importing = true }
                    .buttonStyle(.inkQuiet).accessibilityIdentifier("reading.import")
            }
            TextEditor(text: field(\.text))
                .focused($writing, equals: .text)
                .font(.system(size: 16, design: .serif))
                .frame(minHeight: 250)
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.stroke, lineWidth: 0.7))
                .accessibilityLabel("Complete reading text").accessibilityIdentifier("reading.text")
            Text("\(drafts.envelope.draft.text.unicodeScalars.count.formatted()) / 200,000 characters · UTF-8 .txt or .md")
                .font(.caption).foregroundStyle(Theme.inkSoft)
            }.disabled(locked)
            if let error = drafts.error { errorLine(error) }
            if drafts.loadFailed {
                Button("Keep saved file and start a fresh draft") { drafts.beginFreshDraft() }
                    .buttonStyle(.inkSecondaryCompact).accessibilityIdentifier("reading.recoverDraft")
            }
            if !localError.isEmpty { errorLine(localError) }
            if !store.readingError.isEmpty { errorLine(store.readingError) }
            if drafts.envelope.pending != nil {
                Text("The exact text stays on this phone until the Short reads save is confirmed.")
                    .font(.caption).foregroundStyle(Theme.inkSoft)
            }
            Button(store.readingSending ? "Sending…" : (drafts.envelope.pending == nil ? "Save and read" : "Retry this reading")) {
                Task {
                    writing = nil
                    localError = ""
                    let expected = drafts.envelope.pending?.id ?? drafts.envelope.draft.id
                    await store.sendReadingDraft()
                    if store.selectedReading?.id == expected { readingID = expected }
                }
            }
            .buttonStyle(.inkPrimary)
            .disabled(store.readingSending || importBusy || drafts.loadFailed || drafts.envelope.draft.validation != nil)
            .accessibilityIdentifier("reading.submit")
            if !drafts.envelope.draft.text.isEmpty, let validation = drafts.envelope.draft.validation {
                Text(validation).font(.caption).foregroundStyle(Theme.inkSoft)
            }
        }
        .overlay { if importBusy { ProgressView("Opening the text…") } }
    }

    @ViewBuilder private var shelf: some View {
        if !store.readingShelf.isEmpty {
            Divider()
            Text("Your readings").font(.system(size: 21, design: .serif))
            ForEach(store.readingShelf) { row in
                Button {
                    readingID = row.id
                    showOriginal = false
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title.strippedEmojis).font(.system(size: 18, design: .serif))
                        Text(row.statusLine).font(.caption).foregroundStyle(Theme.inkSoft)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).accessibilityIdentifier("reading.saved." + row.id)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        Button("Back to readings") { readingID = nil; showOriginal = false }
            .buttonStyle(.inkQuiet).accessibilityIdentifier("reading.back")
        if let row = selected {
            Text(row.statusLine).font(.subheadline).accessibilityIdentifier("reading.status")
            if row.source_saved { Text("Original saved in Short reads").font(.caption).foregroundStyle(Theme.inkSoft) }
            if !row.author.isEmpty { Text(row.author.strippedEmojis).italic().foregroundStyle(Theme.inkSoft) }
            if !row.question.isEmpty {
                Text("Your question").font(.caption)
                Text(row.question.strippedEmojis).textSelection(.enabled)
            }
            if row.status == "prepared" {
                Divider()
                Text(row.answer_title.strippedEmojis).font(.system(size: 23, design: .serif))
                Text("Alicia’s reading · a proposal for you to consider")
                    .font(.caption).foregroundStyle(Theme.inkSoft)
                Text(row.answer.strippedEmojis).font(.system(size: 18, design: .serif))
                    .textSelection(.enabled).accessibilityIdentifier("reading.answer")
            }
            if !row.error.isEmpty {
                errorLine(row.error)
                Button("Ask Alicia to try again") { Task { await store.retryReading(row.id) } }
                    .buttonStyle(.inkSecondaryCompact).accessibilityIdentifier("reading.retry")
            }
            Button(showOriginal ? "Hide original text" : "Show original text") {
                showOriginal.toggle()
                if showOriginal { Task { await store.refreshReading(row.id, source: true) } }
            }.buttonStyle(.inkQuiet).accessibilityIdentifier("reading.original")
            if showOriginal {
                if let original = row.text {
                    let preview = row.sourcePreview ?? original
                    if preview != original {
                        Text("Emoji are omitted in this preview. Copy exact original keeps every character.")
                            .font(.caption).foregroundStyle(Theme.inkSoft)
                    }
                    Button("Copy exact original") { UIPasteboard.general.string = original }
                        .buttonStyle(.inkQuiet).accessibilityIdentifier("reading.copyOriginal")
                    Text(preview).font(.system(size: 16, design: .serif)).textSelection(.enabled)
                        .accessibilityIdentifier("reading.source")
                } else { Text("Loading the saved original…").font(.caption) }
            }
        } else {
            Text("Loading your reading…").font(.subheadline)
        }
        if !store.readingError.isEmpty { errorLine(store.readingError) }
    }

    private func errorLine(_ text: String) -> some View {
        Text(text.strippedEmojis).font(.caption).foregroundStyle(Theme.rose)
    }

    private func importFile(_ url: URL) {
        guard !locked else { return }
        let original = drafts.envelope.draft
        importBusy = true
        Task {
            defer { importBusy = false }
            do {
                let result = try await Task.detached { try ReadingSubmission.importedFile(url, into: original) }.value
                guard drafts.envelope.draft == original, drafts.envelope.pending == nil else {
                    localError = "Your draft changed while the file opened. Import it again when ready."
                    return
                }
                drafts.update(result)
                localError = ""
            } catch { localError = error.localizedDescription }
        }
    }
}
