import SwiftUI

/// Writing to her, as a layer over the page he is already on.
///
/// Hector's build-18 note: *"when I open the text field to talk to Alicia, it
/// should be rendered like a sheet on top of everything else because it's a
/// contextual layer that I'm talking to her on top of any of the sections."*
///
/// That is the whole design. Before this, typing meant leaving — the app swapped
/// to the Dialogue tab, and whatever he had been reading in Mind or looking at
/// in Body went away underneath him. Now the section stays where it was, this
/// comes up over it carrying that section's name and its own saved draft, and
/// closing it puts him back exactly where he was standing.
///
/// Body keeps its own everything: its own draft, its own message list, and a
/// send that goes to the Mac's local model rather than the cloud lane.
struct ConversationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var inspected: Message?
    @State private var sent = false
    @State private var addingReading = false

    /// Frozen by `openConversation()` before this view ever renders. Deriving
    /// it here — even into `@State` on appear — let a dismissing sheet write
    /// one last time under whatever section the app had already moved to.
    private var section: SurfaceContext { store.conversationContext }
    private var privateBody: Bool { section.section == "body" }
    private var busy: Bool { privateBody ? store.privateBodySending : store.isStreaming }
    private var messages: [Message] { privateBody ? store.privateBodyMessages : store.messages }

    private var draft: Binding<String> {
        Binding(get: { store.composerDrafts.text(for: section.section) },
                set: { value in
                    store.composerDrafts.set(value, for: section.section)
                    if privateBody, value.isEmpty {
                        UserDefaults.standard.removeObject(forKey: "alicia.bodyDraftRecordingID")
                    }
                })
    }

    private var canSend: Bool {
        !busy && !store.episodeChoiceSyncing
            && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().background(Theme.stroke)
            conversation
            composer
        }
        .background(Theme.backdrop.ignoresSafeArea())
        .foregroundStyle(Theme.ink)
        .fontDesign(.serif)
        .onAppear { focused = true }
        .sheet(item: $inspected) { message in
            DialogueReviewView(message: message).presentationDetents([.large])
        }
        .sheet(isPresented: $addingReading) {
            ReadingIntakeView().presentationDetents([.large])
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    InkKicker(text: "Writing to Alicia")
                    Text("about " + section.title)
                        .font(.system(size: 22, design: .serif))
                        .accessibilityIdentifier("conversation.context")
                }
                Spacer()
                InkCloseButton { focused = false; dismiss() }
                    .accessibilityIdentifier("conversation.close")
            }
            if privateBody {
                Text("Private · this stays between your phone and your Mac.")
                    .font(.caption).foregroundStyle(Theme.inkSoft)
            }
            if !privateBody {
                Button("Add a reading") { focused = false; addingReading = true }
                    .buttonStyle(.inkQuiet)
                    .accessibilityIdentifier("conversation.addReading")
            }
            // A passage enters through Discuss this, not a leftover global
            // selection from a different room.
            if !privateBody, let work = store.collaboration.dialogueContext {
                HStack {
                    Text("Passage · " + work.sectionTitle.strippedEmojis).font(.caption).foregroundStyle(Theme.inkSoft).lineLimit(1)
                    Spacer()
                    Button("Clear") { store.collaboration.dialogueContext = nil }.buttonStyle(.inkQuiet)
                }.accessibilityIdentifier("workReview.dialogueContext")
            }
            if !privateBody, store.answeringAskID != nil {
                HStack {
                    Text("Replying to · " + store.answeringAskExcerpt.strippedEmojis).font(.caption).foregroundStyle(Theme.inkSoft).lineLimit(1)
                    Spacer()
                    Button("Cancel") { store.cancelAnswering() }.buttonStyle(.inkQuiet)
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 10)
    }

    private var progressLine: String {
        if privateBody { return "Thinking privately on your Mac…" }
        if messages.last?.isDraft == true { return "Alicia is writing…" }
        return store.sendReceived ? "Received. Alicia is thinking…" : "Alicia is thinking…"
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if messages.isEmpty {
                        Text(privateBody
                             ? "Nothing asked here yet. Your body questions stay on your Mac."
                             : "Nothing here yet. Say what you're actually thinking.")
                            .font(.subheadline).italic().foregroundStyle(Theme.inkSoft)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 24)
                    }
                    ForEach(messages) { message in
                        MessageBubble(message: message, inspect: { inspected = $0 }).id(message.id)
                    }
                    if busy {
                        Text(progressLine)
                            .font(.caption).foregroundStyle(Theme.inkSoft)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("thinking")
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                guard let last = messages.last else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
            }
            .onChange(of: messages.last?.text) { _, _ in
                guard busy, let last = messages.last else { return }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
            .onChange(of: busy) { _, isBusy in
                guard !isBusy, let last = messages.last else { return }
                // The keyboard returns when a send finishes. Keep her reply in view.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .task {
                if !privateBody { await store.refreshConversation() }
                if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if sent, draft.wrappedValue.isEmpty {
                Text(privateBody ? "Asked. Her answer appears above."
                                 : "Sent. Her reply appears above, and stays in Dialogue.")
                    .font(.caption).foregroundStyle(Theme.inkSoft)
            }
            // The error sits beside the send it is about.
            EpisodeErrorLine()
            HStack(spacing: 10) {
                TextField("Say what you're thinking…", text: draft, axis: .vertical)
                    .lineLimit(1...6)
                    .font(.system(size: 17, design: .serif))
                    .focused($focused)
                    .disabled(!privateBody && busy)
                    .padding(.horizontal, 13).padding(.vertical, 11)
                    .background(Theme.paper.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.stroke, lineWidth: 0.7))
                    .accessibilityIdentifier("conversation.field")
                Button { send() } label: {
                    InkSubmitArrow(size: 27, color: canSend ? Theme.ink : Theme.inkSoft.opacity(0.4), seed: 23)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send to Alicia")
                .accessibilityIdentifier("conversation.send")
                // Speaking is the walk, and only the walk. Leaving here keeps
                // the draft exactly as it stands; the two are separate records.
                // Send is this sheet's primary, so Walk is the outlined one.
                Button("Walk") {
                    focused = false
                    dismiss()
                    store.openWalk(surface: section)
                }
                .buttonStyle(.inkSecondaryCompact)
                .accessibilityLabel("Walk and think aloud about " + section.title)
                .accessibilityIdentifier("conversation.walk")
            }

        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 14)
        .background(Theme.paper)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 0.7) }
    }

    private func send() {
        let text = draft.wrappedValue
        guard canSend else { return }
        if privateBody {
            store.sendPrivateBody(text, recordingID: UserDefaults.standard
                .string(forKey: "alicia.bodyDraftRecordingID") ?? "")
            draft.wrappedValue = ""
            sent = true
        } else {
            sent = false
            let sourceSection = section.section
            let drafts = store.composerDrafts
            // Keep the durable draft until the server acknowledges this send.
            // A validation/transport failure leaves his exact words editable.
            store.send(text, surfaceContext: section) { confirmed in
                if confirmed { drafts.acknowledge(text, for: sourceSection) }
                sent = confirmed
            }
        }
    }
}
