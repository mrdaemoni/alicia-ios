import SwiftUI

/// A playlist on Studio's shelf — a queue Hector built to listen to whole.
struct PlaylistRow: View {
    let playlist: Playlist

    private var subtitle: String {
        let pieces = playlist.items.count == 1 ? "1 piece" : "\(playlist.items.count) pieces"
        let mins = Int((playlist.duration / 60).rounded())
        // Length is the thing he's choosing on — "is this the drive or the walk".
        let length = mins > 0 ? " · \(mins) min" : ""
        // Say plainly when part of it can't play yet rather than letting him
        // find out at a red light.
        let pending = playlist.items.count - playlist.ready
        let warming = pending > 0 ? " · \(pending) still warming" : ""
        return pieces + length + warming
    }

    var body: some View {
        HStack(spacing: 14) {
            // A stack of leaves, drawn — not a stock artwork tile.
            StippleIllustration(seed: playlist.name.inkSeed, dots: 260,
                                animated: false)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.stroke))
            VStack(alignment: .leading, spacing: 3) {
                InkTitle(text: playlist.name, size: 16, weight: .semibold)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.inkSoft)
            }
            Spacer()
            InkChevron(pointing: .right, size: 14)
        }
        .padding(10)
        .contentShape(Rectangle())
    }
}

/// One queue, opened: play it whole, re-sequence it, let pieces go.
struct PlaylistDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let playlistID: String

    @State private var renaming = false
    @State private var draftName = ""
    @State private var confirmingDelete = false
    @State private var editing = false
    /// The piece being read along with — tapping a row plays it and opens it.
    @State private var opened: Playlist.Item?

    /// Always read through the store so a mutation's refreshed shelf shows
    /// up here without a local copy to reconcile.
    private var playlist: Playlist? {
        store.playlists.first { $0.id == playlistID }
    }

    var body: some View {
        Group {
            if let playlist {
                content(playlist)
            } else {
                // Deleted from under us (or from another device).
                VStack(spacing: 8) {
                    InkSpark(size: 14, color: Theme.inkSoft, seed: 3)
                    Text("This playlist is gone.")
                        .font(.system(size: 15, design: .serif)).italic()
                        .foregroundStyle(Theme.inkSoft)
                }
                .frame(maxWidth: .infinity, minHeight: 320)
            }
        }
        // v40: a queue opened from Studio stays in Studio's room.
        .presenceBackground(.studio, store: store)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { InkBackButton() }
            ToolbarItem(placement: .principal) {
                InkTitleLine(text: playlist?.name ?? "Playlist", size: 16)
            }
        }
        .task { await store.loadPlaylists() }
    }

    @ViewBuilder
    private func content(_ playlist: Playlist) -> some View {
        List {
            Section {
                header(playlist)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            Section {
                ForEach(Array(playlist.items.enumerated()), id: \.element.id) { i, item in
                    PlaylistItemRow(item: item, index: i, playlist: playlist)
                        .listRowBackground(Color.clear)
                        .contentShape(Rectangle())
                        .accessibilityAddTraits(.isButton)
                        .onTapGesture {
                            // Start it playing AND open it, so he can read
                            // along with her rather than staring at a list.
                            store.playPlaylist(playlist, from: i)
                            opened = item
                        }
                        .moveDisabled(playlist.isDailyBriefing)
                        .deleteDisabled(playlist.isDailyBriefing)
                }
                .onMove { from, to in
                    var ids = playlist.items.map(\.id)
                    ids.move(fromOffsets: from, toOffset: to)
                    Task { await store.reorderPlaylist(playlist.id, order: ids) }
                }
                .onDelete { offsets in
                    let ids = offsets.map { playlist.items[$0].id }
                    Task {
                        for id in ids {
                            await store.removeFromPlaylist(playlist.id, itemID: id)
                        }
                    }
                }
            } header: {
                InkKicker(text: "In order")
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(editing ? .active : .inactive))
        // Read along while she reads aloud. Episodes have no text to show,
        // so only the written pieces open.
        .sheet(item: $opened) { item in
            if item.kind == "episode" {
                EpisodeNotesSheet(title: item.title, label: item.source)
            } else {
                SynthesisReader(featured: FeaturedSynthesis(
                    title: item.title,
                    excerpt: String(item.body.prefix(220)),
                    body: item.body,
                    date: item.source == "scaleofus_original" ? "Scaleofus · Original recording" : item.source,
                    speechChunks: item.speechChunks,
                    speechDuration: item.duration,
                    stableReadingID: item.readable.stableID,
                    displayTitle: item.displayTitle))
            }
        }
        .alert("Name this playlist", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") {
                let name = draftName
                Task { await store.renamePlaylist(playlist.id, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete \"\(playlist.name)\"?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                Task {
                    await store.deletePlaylist(playlist.id)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The syntheses stay on the shelf — only the queue goes.")
        }
    }

    private func header(_ playlist: Playlist) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                StippleIllustration(seed: playlist.name.inkSeed, dots: 520,
                                    animated: true)
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Theme.stroke))
                VStack(alignment: .leading, spacing: 5) {
                    InkTitle(text: playlist.name, size: 21, weight: .semibold)
                    Text("\(playlist.items.count) pieces · "
                         + "\(Int((playlist.duration / 60).rounded())) min")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSoft)
                    if !playlist.isFullyReady {
                        Text("\(playlist.items.count - playlist.ready) still in her voice")
                            .font(.caption)
                            .italic()
                            .foregroundStyle(Theme.inkSoft.opacity(0.8))
                    }
                }
                Spacer()
            }

            // The one thing this page is for: play the queue whole. Filled
            // ink, with her play glyph inside the words.
            Button { store.playPlaylist(playlist) } label: {
                HStack(spacing: 10) {
                    InkPlayPause(playing: false, size: 20, color: Theme.paper, seed: playlist.id.inkSeed)
                    Text("Play all")
                }
            }
            .buttonStyle(.inkPrimary)
            .disabled(playlist.items.isEmpty)
            // Tending the queue: quiet words, and the one that removes in
            // seal red so it never reads as a sibling of RENAME.
            if !playlist.isDailyBriefing {
                HStack(spacing: 18) {
                    Button(editing ? "Done" : "Reorder") {
                        withAnimation { editing.toggle() }
                    }
                    .buttonStyle(.inkQuiet)
                    Button("Rename") {
                        draftName = playlist.name
                        renaming = true
                    }
                    .buttonStyle(.inkQuiet)
                    Spacer()
                    Button("Delete") { confirmingDelete = true }
                        .buttonStyle(.inkDestructiveCompact)
                }
            }
        }
        .padding(.vertical, 6)
    }

}

private struct PlaylistItemRow: View {
    @Environment(AppStore.self) private var store
    let item: Playlist.Item
    let index: Int
    let playlist: Playlist

    private var isCurrent: Bool {
        store.reader.playlistName == playlist.name
            && store.reader.queuePosition == index
            && store.reader.isActive
    }

    var body: some View {
        HStack(spacing: 12) {
            if isCurrent, store.reader.isSpeaking {
                InkWaveBars(size: 14, color: Theme.accent, seed: item.id.inkSeed)
                    .frame(width: 20)
            } else {
                Text("\(index + 1)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.inkSoft)
                    .frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.visibleTitle.strippedEmojis)
                    .font(.system(size: 14, design: .serif).weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Theme.accentSoft : Theme.ink)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if item.duration > 0 {
                        Text(item.duration.asClock)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.inkSoft)
                    }
                    if !item.isReady {
                        // Honest about what can't play yet.
                        Text("WARMING")
                            .font(.system(size: 8, design: .monospaced).weight(.semibold))
                            .tracking(1.2)
                            .foregroundStyle(Theme.amber)
                    }
                }
            }
            Spacer()
            // Tapping the row plays it and opens the read-along — it goes
            // somewhere, so it carries her chevron.
            InkChevron(pointing: .right, size: 12, color: Theme.inkSoft, seed: item.id.inkSeed)
        }
        .padding(.vertical, 4)
    }
}

/// Shownotes for a queued episode — the read-along for something that has
/// no body text of its own.
struct EpisodeNotesSheet: View {
    @Environment(AppStore.self) private var store
    let title: String
    let label: String
    @State private var notes: AttributedString?
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                InkTitle(text: title, size: 21, weight: .semibold)
                InkRule()
                if loading {
                    ProgressView("Fetching shownotes…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if let notes {
                    Text(notes)
                        .font(.system(size: 15, design: .serif))
                        .lineSpacing(5)
                        .textSelection(.enabled)
                } else {
                    HStack(spacing: 8) {
                        InkSpark(size: 11, color: Theme.inkSoft, seed: 13)
                        Text("No shownotes for this one.")
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkSoft)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            }
            .padding(24)
            .padding(.bottom, 40)
        }
        .presentationBackground(Theme.paper)
        .task {
            // A queued episode keeps its label in `source`; that's all the
            // shownotes lookup needs.
            let md = await store.episodeNotes(
                for: Track(title: title, mood: "", duration: 0, symbol: "",
                           label: label))
            notes = md.isEmpty ? nil : EpisodeDetailView.render(md)
            loading = false
        }
    }
}

/// "Add to a playlist" — pick an existing queue or start a new one.
struct AddToPlaylistSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let synthesis: FeaturedSynthesis

    @State private var newName = ""
    @State private var working = false

    private var holding: Set<String> { store.playlistsHolding(synthesis.pinID) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(synthesis.title.strippedEmojis)
                        .font(.system(.headline, design: .serif))
                        .fixedSize(horizontal: false, vertical: true)

                    InkKicker(text: "Add to")

                    if store.editablePlaylists.isEmpty {
                        Text("No playlists yet — name one below and this becomes its first piece.")
                            .font(.system(size: 14, design: .serif)).italic()
                            .foregroundStyle(Theme.inkSoft)
                    }

                    ForEach(store.editablePlaylists) { playlist in
                        Button {
                            toggle(playlist)
                        } label: {
                            HStack(spacing: 12) {
                                InkPinMark(pinned: holding.contains(playlist.id),
                                           size: 20, seed: playlist.id.inkSeed)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .font(.system(size: 15, design: .serif))
                                        .foregroundStyle(Theme.ink)
                                    Text("\(playlist.items.count) pieces · "
                                         + "\(Int((playlist.duration / 60).rounded())) min")
                                        .font(.caption2)
                                        .foregroundStyle(Theme.inkSoft)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(working)
                    }

                    InkSection(kicker: "Or start a new one") {
                        HStack(spacing: 10) {
                            TextField("Name it — Drive, Walk, Sunday…", text: $newName)
                                .submitLabel(.done)
                                .onSubmit { create() }
                                .inkField()
                            Button(action: create) {
                                InkSubmitArrow(size: 24).frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Create playlist")
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty
                                      || working)
                        }
                    }
                }
                .padding(24)
            }
            // v40: a queue opened from Studio stays in Studio's room — the
            // same ground as AddEpisodeSheet, so queueing looks identical.
            .presenceBackground(.studio, store: store)
            .inkSheetPage("Listen later")
        }
        .presentationBackground(Theme.paper)
        .presentationDetents([.medium, .large])
        .task { await store.loadPlaylists() }
    }

    private func toggle(_ playlist: Playlist) {
        working = true
        Task {
            if holding.contains(playlist.id) {
                await store.removeFromPlaylist(playlist.id, itemID: synthesis.pinID)
            } else {
                await store.addToPlaylist(playlist.id, synthesis: synthesis)
            }
            working = false
        }
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        working = true
        Task {
            await store.createPlaylist(named: name)
            // Newest first, so the one just made is the head of the shelf —
            // add straight into it rather than making him tap again.
            if let made = store.editablePlaylists.first(where: { $0.name == name }) {
                await store.addToPlaylist(made.id, synthesis: synthesis)
            }
            newName = ""
            working = false
        }
    }
}

/// The affordance itself — a word, on any synthesis.
struct AddToPlaylistLine: View {
    @Environment(AppStore.self) private var store
    let synthesis: FeaturedSynthesis
    @State private var picking = false

    private var queued: Bool { !store.playlistsHolding(synthesis.pinID).isEmpty }

    var body: some View {
        // Opens the picker — a quiet action, the same words and size as the
        // episode's own "Listen later".
        Button(queued ? "Queued" : "Listen later") { picking = true }
            .buttonStyle(.inkQuiet)
        .sheet(isPresented: $picking) {
            AddToPlaylistSheet(synthesis: synthesis)
        }
    }
}
