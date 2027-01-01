import SwiftUI
import Observation
import AVFoundation
import MediaPlayer
import WidgetKit
import CryptoKit

@MainActor
@Observable
final class AppStore {
    // Content — starts EMPTY in live mode: sample messages are seeded only
    // in mock mode (see init), so an unreachable backend never puts words
    // in Alicia's mouth that she didn't say.
    var messages: [Message] = []
    var thoughts: [Thought] = []
    var tracks: [Track] = []
    var gallery: [Artwork] = []
    var health: [HealthMetric] = []
    let readingDrafts: ReadingDraftStore
    var readingShelf: [ReadingPass] = []
    var selectedReading: ReadingPass?
    var readingSending = false
    var readingError = ""

    func refreshReadings() async {
        switch await service.readingShelf() {
        case .value(let shelf): readingShelf = shelf.readings; readingError = ""
        case .rejected(let error): readingError = error
        case .unavailable: readingError = "The reading shelf is unavailable. Your draft stays on this phone."
        case .cancelled: return
        }
        if let pending = readingDrafts.envelope.pending {
            await refreshReading(pending.id)
        }
    }

    func refreshReading(_ id: String, source: Bool = false) async {
        switch await service.reading(id: id, source: source) {
        case .value(let response):
            guard let row = response.reading, row.id == id else { return }
            if let pending = readingDrafts.envelope.pending, pending.id == row.id, !pending.matches(row) {
                readingError = "The reading receipt does not match your draft. Your original is kept."
                return
            }
            acceptReading(row)
            readingError = ""
            readingDrafts.acknowledge(row)
        case .rejected(let error): readingError = error
        case .unavailable: readingError = "The reading is not reachable right now. Its last confirmed state and your draft are kept."
        case .cancelled: return
        }
    }

    func sendReadingDraft() async {
        guard !readingSending, let pending = readingDrafts.freeze() else { return }
        readingSending = true
        defer { readingSending = false }
        switch await service.submitReading(pending) {
        case .value(let response):
            guard let row = response.reading, pending.matches(row) else {
                readingError = "The save could not be confirmed. Your reading draft is kept."
                return
            }
            acceptReading(row)
            readingDrafts.acknowledge(row)
            readingError = ""
        case .rejected(let error):
            // A definite rejection releases the frozen send, preserving all
            // text as an editable draft with a fresh receipt.
            readingError = error
            readingDrafts.reject()
        case .unavailable:
            readingError = "The save could not be confirmed. Your draft is kept; retry sends the same reading."
        case .cancelled: return
        }
    }

    func retryReading(_ id: String) async {
        switch await service.retryReading(id: id) {
        case .value(let response):
            guard let row = response.reading, row.id == id else {
                readingError = "The reading retry could not be confirmed. Its original is kept."
                return
            }
            acceptReading(row); readingError = ""
        case .rejected(let error): readingError = error
        case .unavailable: readingError = "The retry could not be confirmed. The saved original is kept."
        case .cancelled: return
        }
    }

    private func acceptReading(_ row: ReadingPass) {
        var value = row
        if let prior = selectedReading, prior.id == row.id, prior.updated_at > row.updated_at { return }
        if value.text == nil, let prior = selectedReading,
           prior.id == row.id, prior.source_sha256 == row.source_sha256 { value.text = prior.text }
        selectedReading = value
        readingShelf.removeAll { $0.id == value.id }
        readingShelf.append(value)
        readingShelf.sort { $0.created_at > $1.created_at }
    }

    // One global spend boundary, read from and written to the Mac Mini. The
    // phone does not keep an independent preference that could lie after a
    // reinstall or while another client changes the mode.
    var intelligenceMode: IntelligenceModeState = .balanced
    var intelligenceModeSaving = false
    var intelligenceModeError = ""
    private var intelligenceModeRevision = 0
    private var connectionRecoveryTask: Task<Void, Never>?
    var connectionRecovering: Bool { connectionRecoveryTask != nil }

    // Player state — real AVPlayer for backend tracks, ticker fallback for
    // sample data (see "Studio player" below)
    var nowPlaying: Track?
    var isPlaying = false
    var progress: Double = 0        // 0...1 through the current track
    var playbackRate: Float = 1.0   // 1× → 1.5× → 2× (cycleRate)
    var isScrubbing = false         // finger on the scrub slider

    private let service: AliciaService
    private var ticker: Task<Void, Never>?
    /// Stable per-send receipts let a lost typed health response be retried
    /// without duplicating the private journal event.
    private var pendingSendRequestIDs: [String: String] =
        UserDefaults.standard.dictionary(forKey: "alicia.pendingHealthSendReceipts") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(pendingSendRequestIDs, forKey: "alicia.pendingHealthSendReceipts") }
    }
    /// True when the app fell back to `MockAliciaService` (no Secrets.plist
    /// / no override — see `AliciaConfig.makeService`). Sample data is a
    /// mock-mode-only affordance: it must never masquerade as her live
    /// words, and it must never reach the real home-screen widget.
    let isMock: Bool

    /// Reads any page in her prepared natural voice. Shares the audio session with the podcast
    /// player, so the two hand off rather than talk over each other.
    let reader = SpeechReader()
    /// CL-20261015-steerable-briefing: Higher · Lower · Again on the morning briefing.
    let briefingSteering = BriefingSteeringController()
    let bodyStore: BodyStore
    let collaboration: CollaborationStore
    let voiceArchive: VoiceArchive
    let chatOutbox: ChatSendOutbox
    var walkRecordingID = UserDefaults.standard.string(forKey: "alicia.walkRecordingID") ?? "" {
        didSet { UserDefaults.standard.set(walkRecordingID, forKey: "alicia.walkRecordingID") }
    }

    init(service: AliciaService) {
        self.service = service
        self.readingDrafts = ReadingDraftStore(url: service is MockAliciaService
            ? FileManager.default.temporaryDirectory.appendingPathComponent("reading-preview-" + UUID().uuidString + "/draft.json")
            : ReadingDraftStore.defaultURL)
        self.bodyStore = BodyStore(service: service)
        self.isMock = service is MockAliciaService
        self.collaboration = CollaborationStore(service: service,
            defaults: service is MockAliciaService ? UserDefaults(suiteName: "collaboration-preview-" + UUID().uuidString)! : .standard,
            notifications: !(service is MockAliciaService))
        self.voiceArchive = VoiceArchive(root: service is MockAliciaService
            ? FileManager.default.temporaryDirectory.appendingPathComponent("voice-preview-" + UUID().uuidString) : nil)
        self.chatOutbox = ChatSendOutbox(directory: service is MockAliciaService
            ? FileManager.default.temporaryDirectory.appendingPathComponent("chat-preview-" + UUID().uuidString) : nil)
        if !isMock { BackgroundVoiceSync.store = self }
        if isMock { messages = SampleData.messages }
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--episode-day-preview") { messages = [] }
        if ProcessInfo.processInfo.arguments.contains("--dialogue-review-preview") {
            messages = [Message(sender: .me, text: "Preview · " + DialogueReview.preview.user_text),
                        Message(sender: .alicia, text: DialogueReview.preview.reply, replyID: DialogueReview.previewID)]
        }
        if ProcessInfo.processInfo.arguments.contains("--collaboration-preview") {
            voiceArchive.seedPreview()
            messages = []
            if ProcessInfo.processInfo.arguments.contains("--collaboration-target-preview") {
                collaboration.route = CollaborationRoute(candidateID: "preview-candidate", goalID: CollaborationPreview.goalID, connectionID: CollaborationPreview.connectionID)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--sessions-preview") {
            voiceArchive.seedSessionsPreview()
        }
        if ProcessInfo.processInfo.arguments.contains("--mac-sent-preview") {
            voiceArchive.seedMacSentPreview()
        }
        if ProcessInfo.processInfo.arguments.contains("--voice-evidence-preview") {
            voiceArchive.seedPreview()
            messages = [Message(sender: .me, text: "Preview · I want to revisit the criteria for ending a commitment.",
                                recordingID: VoiceArchive.previewID)]
            episodeDay = EpisodeDay.preview
            if ProcessInfo.processInfo.arguments.contains("--voice-mac-preview") {
                voiceArchive.seedMacPreview(state: ProcessInfo.processInfo.arguments.contains("--voice-mac-recording") ? "capturing" : ProcessInfo.processInfo.arguments.contains("--voice-mac-waiting") ? "waiting_for_audio" : "ready")
            }
            if ProcessInfo.processInfo.arguments.contains("--voice-reply-media-preview") {
                messages.append(Message(sender: .alicia, text: "Preview · Start with one criterion you can use today.",
                    replyID: "preview-saved-audio", voiceURL: URL(fileURLWithPath: "/inert-preview-only.wav")))
                messages.append(Message(sender: .alicia, text: "Preview · The saved reply is here even when its original audio did not reach the phone.",
                    replyID: "preview-recovered-reply", canReadVoiceReply: true))
            }
            if ProcessInfo.processInfo.arguments.contains("--voice-save-preview") {
                pendingWalkSave = nil
                walkRecordingID = VoiceArchive.previewID
                walkEpisodeID = "S15E07"; walkDraft = "Preview reflection about a useful criterion."
                walkPrompt = "Preview — what would help you decide?"
                showWalk = true
            }
        }
#endif
        reader.service = service
        LivePresenceClient.shared.configure(service: service, playbackLevel: { [weak self] in
            guard let self, self.reader.isActuallySpeaking,
                  PresencePlaybackPolicy.shared(kind: self.reader.current?.kind ?? "", stableID: self.reader.current?.stableID),
                  let position = self.reader.currentPosition(), position.fileTime.isFinite,
                  self.reader.narrationChunks.indices.contains(position.index),
                  self.reader.narrationChunks[position.index].timingStatus == "ready",
                  !self.reader.narrationChunks[position.index].cues.isEmpty else { return 0 }
            return BriefingPlanner.voiceLevel(self.reader.narrationChunks, at: position, speaking: true, clock: 0)
        }) { [weak self] in
            guard let self else { return false }
            let sharedReading = PresencePlaybackPolicy.shared(kind: self.reader.current?.kind ?? "",
                stableID: self.reader.current?.stableID)
            return self.isActuallyPlaying || (self.reader.isActuallySpeaking && sharedReading)
        }
        briefingSteering.configure(service: service, reader: reader)
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-steer-preview"),
           ProcessInfo.processInfo.arguments.contains("--steer-live-audio") {
            // Real local playback from the card; the mock answers steers and receipts.
            morningBriefing = BriefingSteeringPreview.briefing()
        } else if ProcessInfo.processInfo.arguments.contains("--morning-briefing-steer-preview") {
            let args = ProcessInfo.processInfo.arguments
            let briefing = BriefingSteeringPreview.briefing()
            morningBriefing = briefing
            let pieces = BriefingPlanner.path(briefing.segments, dial: 0, fromSegment: 0, resolve: { URL(string: $0) })
            reader.prepareSteeringPreview(Readable(title: briefing.title, body: briefing.text, kind: "note",
                speechChunks: pieces, stableID: "morning:" + briefing.id), pieces: pieces,
                finished: args.contains("--steer-ended-preview"))
            briefingSteering.preparePreview(briefing, ended: args.contains("--steer-ended-preview"),
                line: args.contains("--steer-line-preview") ? briefing.steering?.line("higher") : nil)
        }
#endif
        // Presence telemetry rides the same service (and is a no-op on the
        // mock, so previews and a missing Secrets.plist send nothing).
        PresenceTracker.shared.configure(service: service)
        // A reading and an episode are both "her, in your ears" — only one
        // of them at a time.
        reader.willStartReading = { [weak self] in self?.pauseForReading() }
        reader.episodeProgress = { [weak self] label, position, rate in
            self?.observeEpisodePlayback(label: label, position: position, rate: rate)
        }
        reader.episodeStopped = { [weak self] ended in self?.flushEpisodePlayback(ended: ended) }
        Task { await load() }
    }

    /// Step the podcast aside for a reading (paused, not forgotten — the
    /// player bar keeps its position so LISTEN picks it up again).
    private func pauseForReading() {
        guard nowPlaying != nil, isPlaying else { return }
        togglePlay()
    }

    /// Press play on anything on screen.
    func readAloud(_ item: Readable) {
        // A session that only ever reads still deserves lock-screen controls
        // — the podcast player used to be the only thing that armed them.
        configureRemoteCommandsOnce()
        if let label = item.episodeID, let track = track(forLabel: label) { chooseEpisode(track) }
        reader.read(item)
    }

    /// Preparing text does not pause the episode or count as listening.
    func prepareEpisodeReading(_ track: Track, prepare: Bool) async -> SpeechStatus {
        guard let label = track.label else { return .unavailable }
        return await service.episodeReading(episodeID: label, prepare: prepare)
    }
    func readAlongWithEpisode(_ track: Track, chunks: [SpeechChunk], duration: Double) {
        let readingID = "episode-reading:" + (track.label ?? track.title)
        if reader.current?.stableID == readingID { return }
        let position = nowPlaying?.label == track.label ? progress * track.duration : 0
        let text = chunks.first?.spokenText ?? ""
        guard !text.isEmpty else { return }
        readAloud(Readable(title: track.title, body: text, kind: "episode", speechChunks: chunks,
            speechDuration: duration, episodeID: track.label, stableID: readingID,
            textSource: "machine_audio_transcript"))
        if position > 0 { reader.seekToNarration(seconds: position) }
    }

    // MARK: the episode and the day
    var episodeDay: EpisodeDay?
    var episodeError = ""
    var showWalk = false
    /// The full-screen morning briefing room (Hector, 2026-10-17). Opens when a
    /// briefing starts; closing it leaves the briefing playing in the bar.
    var showBriefingStage = false
    var walkPrompt = UserDefaults.standard.string(forKey: "alicia.walkPrompt") ?? "" {
        didSet { UserDefaults.standard.set(walkPrompt, forKey: "alicia.walkPrompt") }
    }
    var walkEpisodeID = UserDefaults.standard.string(forKey: "alicia.walkEpisodeID") ?? ""
    /// The section a walk was started from, when it was not started from an
    /// episode. Empty for an episode walk.
    var walkSurface = UserDefaults.standard.string(forKey: "alicia.walkSurface") ?? ""
    var walkDraft = UserDefaults.standard.string(forKey: "alicia.walkDraft") ?? "" {
        didSet { UserDefaults.standard.set(walkDraft, forKey: "alicia.walkDraft") }
    }
    var walkRequestID = UserDefaults.standard.string(forKey: "alicia.walkRequestID") ?? UUID().uuidString
    var pendingWalkSave: [String: String]? = UserDefaults.standard.dictionary(forKey: "alicia.pendingWalkSave") as? [String: String] {
        didSet {
            if let pendingWalkSave { UserDefaults.standard.set(pendingWalkSave, forKey: "alicia.pendingWalkSave") }
            else { UserDefaults.standard.removeObject(forKey: "alicia.pendingWalkSave") }
        }
    }
    var isSavingWalk = false
    private var framePoll: Task<Void, Never>?
    private var lastObservedPlayback: EpisodePlaybackReceipt? = {
        guard let data = UserDefaults.standard.data(forKey: "alicia.lastObservedPlayback") else { return nil }
        return try? JSONDecoder().decode(EpisodePlaybackReceipt.self, from: data)
    }()
    var nextEpisodeTrack: Track? {
        guard let latest = EpisodeContinuation.latest(local: lastObservedPlayback, server: episodeDay?.latest_playback) else { return nil }
        return EpisodeContinuation.next(after: latest.episode_id, tracks: tracks)
    }
    private var playbackLabel = ""
    private var playbackPosition: Double = 0
    private var playbackClock: TimeInterval = 0
    private var playbackAccumulated: Double = 0
    private var playbackFlushing = false
    private var episodeChoiceNeedsRefresh = false
    private var playbackOutbox: [[String: Any]] =
        UserDefaults.standard.array(forKey: "alicia.playbackOutbox") as? [[String: Any]] ?? []

    private var contextActivityRevision = 0
    private var contextSettingsRevision = 0

    func noteContextActivity() {
        contextActivityRevision += 1
        ThoughtReturnNotifier.cancel()
    }

    func contextEnrichment(_ replyID: String = "") async -> ContextEnrichment? {
        await service.contextEnrichment(replyID: replyID)
    }

    func refreshContextGraph() async {
        if let fresh = await service.contextGraph() { contextGraph = fresh; contextGraphError = "" }
        else if contextGraph == nil { contextGraphError = "Your context graph could not be reached." }
    }

    func refreshIntelligenceMode() async {
        guard !intelligenceModeSaving else { return }
        let revision = intelligenceModeRevision
        let fresh = await service.intelligenceMode()
        // A retry read must not overwrite a setting changed while it waited.
        guard revision == intelligenceModeRevision, !intelligenceModeSaving else { return }
        if let fresh {
            intelligenceMode = fresh
            intelligenceModeError = ""
        } else if !isMock {
            intelligenceModeError = "The Mac Mini did not report its intelligence mode."
        }
    }

    func setLocalIntelligence(_ enabled: Bool) async {
        guard !intelligenceModeSaving else { return }
        intelligenceModeRevision += 1
        intelligenceModeSaving = true
        intelligenceModeError = ""
        let previous = intelligenceMode
        intelligenceMode.mode = enabled ? "local_first" : "balanced"
        intelligenceMode.paidModelAPIs = !enabled
        defer { intelligenceModeSaving = false }
        if let saved = await service.setIntelligenceMode(enabled ? "local_first" : "balanced") {
            intelligenceMode = saved
        } else {
            intelligenceMode = previous
            intelligenceModeError = "That change was not saved. Alicia kept the previous mode."
        }
    }
    func refreshContextElevation() async {
        if let fresh = await service.contextElevation() { contextElevation = fresh }
    }
    func refreshContextArrangement() async {
        if let fresh = await service.contextArrangement() { contextArrangement = fresh }
    }
    func contextNode(_ id: String) async -> (node: ContextNode, related: [ContextNode])? {
        await service.contextNode(id: id)
    }
    func contextGraphAct(_ mutation: ContextGraphMutation) async -> ContextGraphMutationResult? {
        await service.contextGraphAct(mutation)
    }
    func contextTranslate(title: String) async -> ContextTranslation? {
        await service.contextTranslate(title: title)
    }

    func contextSource(_ replyID: String, itemID: String) async -> ContextSource? {
        await service.contextSource(replyID: replyID, itemID: itemID)
    }

    func changeContext(_ change: ContextChange) async -> ContextChangeResult? {
        noteContextActivity()
        let revision = contextActivityRevision
        if change.action == "settings" { contextSettingsRevision += 1 }
        let settingsRevision = contextSettingsRevision
        if change.action == "settings", !change.followups_enabled { ThoughtReturnNotifier.setLocalEnabled(false) }
        let result = await service.changeContext(change)
        if result?.ok == true, let fresh = result?.context {
            if change.action == "settings", settingsRevision == contextSettingsRevision {
                ThoughtReturnNotifier.setLocalEnabled(change.followups_enabled)
            }
            if revision == contextActivityRevision { await syncThoughtReturn(fresh) }
        }
        return result
    }

    private func syncThoughtReturn(_ supplied: ContextEnrichment? = nil) async {
        if collaboration.state != nil { ThoughtReturnNotifier.cancel(); return }
        guard service is LiveAliciaService, !showWalk, !isWalking, !isStreaming else { return }
        let revision = contextActivityRevision
        let fresh: ContextEnrichment?
        if let supplied { fresh = supplied } else { fresh = await service.contextEnrichment(replyID: "") }
        guard revision == contextActivityRevision, let fresh else { return }
        await ThoughtReturnNotifier.sync(fresh)
    }

    func refreshEpisodeDay() async {
        if let fresh = await service.episodeDay(day: "") {
            acceptEpisodeDay(fresh)
        }
        await syncThoughtReturn()
    }

    /// One shared conversation topic, immediately visible while its receipt syncs.
    func chooseEpisode(_ track: Track) {
        guard let label = track.label, !label.isEmpty else { return }
        guard label.range(of: #"^S\d{1,2}E\d{2}$"#, options: .regularExpression) != nil else {
            episodeError = "This recording isn't available as an episode conversation yet."
            return
        }
        let chosen = EpisodeDay.choosing(.init(id: label, title: track.title, source_paths: []), previous: episodeDay)
        if episodeDay?.episode?.id == label, episodeDay?.episode_basis == "selected", episodeDay?.date == chosen.date { return }
        noteContextActivity()
        episodeDay = chosen
        playbackOutbox.append(["action": "selected", "episode_id": label,
            "event_id": UUID().uuidString, "observed_at": ISO8601DateFormatter().string(from: .now),
            "title": track.title])
        UserDefaults.standard.set(playbackOutbox, forKey: "alicia.playbackOutbox")
        Task { await flushPlaybackOutbox() }
    }

    private var pendingEpisodeChoice: [String: Any]? {
        playbackOutbox.last {
            guard $0["action"] as? String == "selected",
                  let time = $0["observed_at"] as? String,
                  let date = ISO8601DateFormatter().date(from: time) else { return false }
            return Calendar.current.isDateInToday(date)
        }
    }

    var episodeChoiceSyncing: Bool { pendingEpisodeChoice != nil || episodeChoiceNeedsRefresh }

    func retryEpisodeSync() { Task { await flushPlaybackOutbox() } }

    private func acceptEpisodeDay(_ fresh: EpisodeDay) {
        if let pending = pendingEpisodeChoice, let label = pending["episode_id"] as? String {
            // A stale fetch/receipt cannot restore the previous topic during a switch.
            if fresh.episode?.id != label {
                episodeDay = .choosing(.init(id: label, title: pending["title"] as? String ?? label,
                                            source_paths: []), previous: episodeDay)
                return
            }
        }
        if let incoming = fresh.snapshot_revision, let current = episodeDay?.snapshot_revision,
           incoming < current { return }
        episodeDay = fresh
        episodeChoiceNeedsRefresh = false
    }

    func loadEpisodeDay(_ date: String) async -> EpisodeDay? {
        await service.episodeDay(day: date)
    }

    func awaitEpisodeFrame() {
        framePoll?.cancel()
        framePoll = Task { [weak self] in
            for _ in 0..<20 {
                guard !Task.isCancelled, let self else { return }
                await self.refreshEpisodeDay()
                if self.episodeDay?.frame_status == "ready" { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    @discardableResult
    func episodeAction(_ action: String, text: String = "", target: String = "",
                       verdict: String = "", episodeID: String? = nil,
                       eventID: String = UUID().uuidString) async -> Bool {
        guard let label = episodeID ?? episodeDay?.episode?.id else { return false }
        noteContextActivity()
        let result = await service.episodeAction([
            "action": action, "episode_id": label, "event_id": eventID,
            "text": text, "target_id": target, "verdict": verdict])
        guard let result, result.ok else {
            episodeError = result?.error ?? "Your change hasn't reached Alicia. Your words are still here; try again."
            return false
        }
        episodeError = ""
        if let day = result.day { acceptEpisodeDay(day) }
        awaitEpisodeFrame()
        return true
    }

    /// A walk is no longer only an episode's walk.
    ///
    /// Hector asked for WALK on the composer band: *"if I type the walk, it
    /// will be able to send me to the walk mode, where I can just probably
    /// speak for a long time in an open-ended manner … and treat it as all the
    /// other walks that are triggered when I listen to either a morning
    /// session or an episode."*
    ///
    /// So a walk now has a subject: the episode when one is playing, otherwise
    /// the section he started it from. The lifecycle is identical either way —
    /// original audio kept, Mac transcript, his review, explicit send. Only
    /// what it is *about* changes, and `walkSurface` is what carries that to
    /// the backend.
    func openWalk(probe: String = "", surface: SurfaceContext? = nil) {
        // A section that does not display the chosen episode is authoritative.
        // Without this, WALK from Body became an episode walk whenever an
        // episode was current, and a Body walk stopped being private.
        if let surface, surface.episode_id.isEmpty {
            openSurfaceWalk(surface, probe: probe)
            return
        }
        guard let episode = episodeDay?.episode else {
            guard let surface else {
                episodeError = "Play an episode in Studio to begin."
                return
            }
            openSurfaceWalk(surface, probe: probe)
            return
        }
        if let pending = pendingWalkSave, pending["episode_id"] != episode.id {
            episodeError = "A reflection for \(pending["episode_id"] ?? walkEpisodeID) still needs its save confirmed. Retry it before starting \(episode.id)."
            walkEpisodeID = pending["episode_id"] ?? walkEpisodeID
            walkRecordingID = pending["recording_id"] ?? walkRecordingID
            showWalk = true
            return
        }
        if walkEpisodeID != episode.id {
            // Keep separate drafts when a new Studio choice opens a different walk.
            var drafts = UserDefaults.standard.dictionary(forKey: "alicia.episodeWalkDrafts") as? [String: [String: String]] ?? [:]
            if (!walkDraft.isEmpty || voiceArchive.hasAudio(walkRecordingID)), !walkEpisodeID.isEmpty {
                drafts[walkEpisodeID] = ["text": walkDraft, "prompt": walkPrompt, "request_id": walkRequestID, "recording_id": walkRecordingID]
            }
            let restored = drafts.removeValue(forKey: episode.id)
            UserDefaults.standard.set(drafts, forKey: "alicia.episodeWalkDrafts")
            walkDraft = restored?["text"] ?? ""
            walkPrompt = restored?["prompt"] ?? probe
            walkRequestID = restored?["request_id"] ?? UUID().uuidString
            walkRecordingID = restored?["recording_id"] ?? walkRequestID
        } else if walkDraft.isEmpty, pendingWalkSave == nil, !voiceArchive.hasAudio(walkRecordingID) {
            walkPrompt = probe
            walkRequestID = UUID().uuidString
            walkRecordingID = walkRequestID
        }
        walkEpisodeID = episode.id
        walkSurface = surface?.section ?? ""
        UserDefaults.standard.set(walkEpisodeID, forKey: "alicia.walkEpisodeID")
        UserDefaults.standard.set(walkRequestID, forKey: "alicia.walkRequestID")
        UserDefaults.standard.set(walkSurface, forKey: "alicia.walkSurface")
        episodeError = ""
        noteContextActivity()
        showWalk = true
    }

    /// The section he started from is the subject. Drafts are kept per subject
    /// exactly as they are per episode, so an unfinished Mind walk is still
    /// there after a Body walk, and neither becomes the other.
    private func openSurfaceWalk(_ surface: SurfaceContext, probe: String) {
        let key = "surface:" + surface.section
        if let pending = pendingWalkSave, pending["episode_id"] != "" || pending["surface"] != surface.section {
            episodeError = "A reflection still needs its save confirmed. Retry it before starting another."
            walkEpisodeID = pending["episode_id"] ?? ""
            walkSurface = pending["surface"] ?? walkSurface
            walkRecordingID = pending["recording_id"] ?? walkRecordingID
            showWalk = true
            return
        }
        if walkSubjectKey != key {
            var drafts = UserDefaults.standard.dictionary(forKey: "alicia.episodeWalkDrafts") as? [String: [String: String]] ?? [:]
            if (!walkDraft.isEmpty || voiceArchive.hasAudio(walkRecordingID)), !walkSubjectKey.isEmpty {
                drafts[walkSubjectKey] = ["text": walkDraft, "prompt": walkPrompt,
                                          "request_id": walkRequestID, "recording_id": walkRecordingID]
            }
            let restored = drafts.removeValue(forKey: key)
            UserDefaults.standard.set(drafts, forKey: "alicia.episodeWalkDrafts")
            walkDraft = restored?["text"] ?? ""
            walkPrompt = restored?["prompt"] ?? probe
            walkRequestID = restored?["request_id"] ?? UUID().uuidString
            walkRecordingID = restored?["recording_id"] ?? walkRequestID
        } else if walkDraft.isEmpty, pendingWalkSave == nil, !voiceArchive.hasAudio(walkRecordingID) {
            walkPrompt = probe
            walkRequestID = UUID().uuidString
            walkRecordingID = walkRequestID
        }
        walkEpisodeID = ""
        walkSurface = surface.section
        UserDefaults.standard.set("", forKey: "alicia.walkEpisodeID")
        UserDefaults.standard.set(walkRequestID, forKey: "alicia.walkRequestID")
        UserDefaults.standard.set(walkSurface, forKey: "alicia.walkSurface")
        episodeError = ""
        noteContextActivity()
        showWalk = true
    }

    /// Which subject the current walk draft belongs to — an episode id, or
    /// `surface:<section>`. One key, so the draft store cannot confuse them.
    var walkSubjectKey: String {
        walkEpisodeID.isEmpty ? (walkSurface.isEmpty ? "" : "surface:" + walkSurface) : walkEpisodeID
    }

    func beginWalkRecording() async -> Bool {
        guard pendingWalkSave == nil else {
            episodeError = "Your previous save needs to finish first. Tap Retry save; the submitted words are kept here."
            return false
        }
        guard showWalk else { return false }
        prepareForRecording()
        // Capturing the original never waits for the Mac or a network request.
        // finishWalk starts/ends the shared server mode when words are submitted.
        return true
    }

    /// `liveText` runs Apple's on-device recognizer alongside the raw sink so
    /// the words can be read back while he is still speaking. It is off by
    /// default — Mac-mode capture deliberately needs microphone permission
    /// only, and the Mac's transcript remains the authority either way. The
    /// full-screen ListeningRoom turns it on because seeing the words land is
    /// the entire reason Hector asked for that screen.
    func startVoiceCapture(_ speech: SpeechTranscriber, id: String, walk: Bool,
                           surface: SurfaceContext? = nil, liveText: Bool = false) throws {
        guard !isMock else { throw CocoaError(.featureUnsupported) }
        let episodeID = walk ? walkEpisodeID : surface?.episode_id ?? episodeDay?.episode?.id ?? ""
        // A walk started from a section carries that section, the same way an
        // episode walk carries its episode. Both are never empty at once.
        let walkSurfaceContext = walk && walkEpisodeID.isEmpty && !walkSurface.isEmpty
            ? SurfaceContext(section: walkSurface, captured_at: voiceTimestamp()) : nil
        let sameEpisode = episodeDay?.episode?.id == episodeID
        var context = VoiceContext(session_id: id, source: walk ? "ios_walk" : "ios_dialogue",
            started_at: voiceTimestamp(), timezone: TimeZone.current.identifier,
            episode_id: episodeID, episode_title: sameEpisode ? episodeDay?.episode?.title ?? "" : episodeID,
            episode_basis: sameEpisode ? episodeDay?.episode_basis ?? "" : "",
            frame_id: sameEpisode ? episodeDay?.frame_id ?? "" : "", question_presented: walk ? walkPrompt : "",
            playback_position_ms: sameEpisode ? episodeDay?.position_ms ?? 0 : 0,
            proactive_id: walk ? nil : answeringAskID)
        context.surface_context = surface ?? walkSurfaceContext
        let privateBody = context.surface_context?.section == "body"
        let review = VoiceReview(destination: walk ? "walk" : answeringAskID == nil ? "dialogue" : "proactive",
                                 proactiveID: walk ? "" : answeringAskID ?? "",
                                 proactiveExcerpt: walk ? "" : answeringAskExcerpt)
        let sink = try voiceArchive.begin(id: id, context: context, review: privateBody ? nil : review)
        let capturePresence: ((Bool, Double) -> Void)? = privateBody ? nil : { active, level in
            LivePresenceClient.shared.capture(session: id, active: active, level: level)
        }
        try speech.start(sink: sink, onSegments: { [weak self] segments in
            guard let self else { return }
            self.voiceArchive.addSegments(segments, to: id)
            Task { await self.syncVoiceArchive() }
        }, onTranscript: { [weak self] text in
            guard let self else { return }
            self.voiceArchive.addTranscript(text, kind: "on_device", to: id)
            Task { await self.syncVoiceArchive() }
        }, liveTranscription: privateBody || liveText, onCaptureState: capturePresence, onCaptureError: { [weak self] error in
            self?.voiceArchive.noteCaptureError(error, id: id)
        })
        Task { await syncVoiceArchive() }
    }

    func syncVoiceArchive() async {
        guard !isMock else { return }
        await voiceArchive.sync(using: service)
        await voiceArchive.advanceProcessing(using: service)
    }
    func refreshVoiceArchive(recordingID: String = "") async {
        guard !isMock else { return }
        await voiceArchive.refresh(using: service, recordingID: recordingID)
        await voiceArchive.advanceProcessing(using: service)
        await reconcileVoiceReplies()
    }
    @discardableResult
    func finalizeVoice(_ id: String, speech: SpeechTranscriber? = nil) -> Bool {
        if speech?.audioCaptureFailed == true { voiceArchive.noteCaptureError("Some audio could not be written.", id: id) }
        let sealed = voiceArchive.finalize(id)
        if sealed { Task { await syncVoiceArchive() } }
        return sealed
    }
    func retryVoiceTranscription(_ id: String) {
        voiceArchive.retryTranscription(id)
        Task { await refreshVoiceArchive() }
    }
    func sendReviewedVoice(_ id: String) async {
        guard voiceArchive.prepareSubmission(id, voice: voiceReplies) else { return }
        if let submission = voiceArchive.recording(id)?.submission,
           submission.destination == "proactive", answeringAskID == submission.proactiveID {
            cancelAnswering()
        }
        await syncVoiceArchive()
        await reconcileVoiceReplies()
        await refreshEpisodeDay()
    }
    private func reconcileVoiceReplies() async {
        // Read history only when a voice receipt completed. The backend is the source of message IDs.
        guard !isStreaming, voiceArchive.recordings.contains(where: { $0.submissionStatus?.state == "completed" }) else { return }
        let before = messages.map(\.id)
        if let history = await service.conversationHistory(), !isStreaming, messages.map(\.id) == before {
            reconcileCompletedChatDrafts(history)
            messages = history.messages.map(historyMessage)
        }
    }
    private func reconcileCompletedChatDrafts(_ history: ConversationHistory) {
        let completed = Set(history.messages.filter { $0.role == "assistant" }
            .compactMap { $0.reply_id.flatMap(UUID.init(uuidString:)) })
        chatOutbox.reconcileCompleted(completed, drafts: composerDrafts)
    }

    func refreshConversation() async {
        guard !isStreaming else { return }
        let before = messages.map(\.id)
        guard let history = await service.conversationHistory(), !isStreaming,
              messages.map(\.id) == before else { return }
        reconcileCompletedChatDrafts(history)
        messages = history.messages.map(historyMessage)
    }

    private func historyMessage(_ row: ConversationHistory.Turn) -> Message {
        let replyID = row.reply_id?.isEmpty == false ? row.reply_id : nil
        let savedVoice = row.role == "assistant" ? voiceArchive.voiceReplyStatus(replyID) : nil
        let existingURL = row.role == "assistant" && replyID != nil
            ? messages.first(where: { $0.sender == .alicia && $0.replyID == replyID })?.voiceURL : nil
        return Message(sender: row.role == "user" ? .me : .alicia, text: row.content,
            date: Self.historyDate(row.ts), messageID: savedVoice?.message_id, replyID: replyID,
            recordingID: row.recording_id?.isEmpty == false ? row.recording_id : nil,
            voiceURL: savedVoice?.voice_path.flatMap(service.voiceReplyURL) ?? existingURL,
            canReadVoiceReply: savedVoice != nil,
            workContext: collaboration.dialogueContext(for: replyID), chatRequestID: row.request_id.flatMap { UUID(uuidString: $0)?.uuidString })
    }
    func voiceEnrichmentFeedback(_ feedback: VoiceEnrichmentFeedback) async -> VoiceEvidenceResult? {
        await service.voiceAction(feedback.body)
    }
    func voiceDetail(_ id: String) async -> VoiceEvidencePayload? {
        guard voiceArchive.recording(id)?.isPrivateBody != true else { return nil }
        return await service.voiceRecordings(recordingID: id)
    }
    func playOriginalVoice(_ id: String) async -> [URL] {
        prepareForRecording()
        return await voiceArchive.playbackFiles(id, using: service)
    }
    func correctVoice(_ id: String, text: String) async -> Bool {
        guard voiceArchive.addTranscript(text, kind: "correction", to: id) else { return false }
        await syncVoiceArchive()
        await refreshEpisodeDay()
        return true
    }
    func deleteOriginalVoice(_ id: String) async {
        do { try voiceArchive.deleteAudio(id); await syncVoiceArchive() }
        catch { voiceArchive.lastError = "Audio deletion needs another attempt." }
    }

    func pauseEpisodeWalk() {
        Task {
            if isWalking {
                _ = await service.modeAction("end_walk", topic: "")
                thinkingMode = "idle"
            }
        }
    }

    func prepareForRecording() {
        if isPlaying { togglePlay() }
        reader.stop()
        voicePlayer?.pause()
    }

    func finishEpisodeWalk(closeOnSuccess: Bool = true, audioOnly: Bool = false) async -> Bool {
        if audioOnly, pendingWalkSave != nil { return false }
        if audioOnly, !voiceArchive.hasAudio(walkRecordingID) {
            episodeError = "There is no saved recording yet. Your words are still here."
            return false
        }
        if (audioOnly || walkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
           voiceArchive.hasAudio(walkRecordingID), pendingWalkSave == nil {
            // Audio-only is a valid saved source, not fabricated transcript text.
            if closeOnSuccess { showWalk = false }
            pauseEpisodeWalk()
            walkRecordingID = ""
            walkRequestID = UUID().uuidString
            UserDefaults.standard.set(walkRequestID, forKey: "alicia.walkRequestID")
            Task { await syncVoiceArchive() }
            return true
        }
        let pending = pendingWalkSave ?? ["text": walkDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                                          "episode_id": walkEpisodeID, "request_id": walkRequestID, "prompt": walkPrompt,
                                          "recording_id": walkRecordingID, "surface": walkSurface]
        let text = pending["text"] ?? ""
        guard !text.isEmpty, !isSavingWalk else { return false }
        guard text.unicodeScalars.count <= 60000 else {
            pendingWalkSave = nil
            episodeError = "Please save this reflection in smaller parts. Your words are still here to edit."
            return false
        }
        pendingWalkSave = pending
        isSavingWalk = true
        defer { isSavingWalk = false }
        guard let receipt = await service.finishWalk(text: text, episodeID: pending["episode_id"] ?? walkEpisodeID,
                                                      requestID: pending["request_id"] ?? walkRequestID, prompt: pending["prompt"] ?? "",
                                                      recordingID: pending["recording_id"] ?? "",
                                                      surface: pending["surface"] ?? walkSurface) else {
            episodeError = "I couldn't confirm the save. The submitted words are kept here; tap Retry save."
            return false
        }
        guard receipt.ok else {
            // Definite rejections remain editable. Only an uncertain result
            // keeps the exact pending submission locked for retry.
            pendingWalkSave = nil
            walkRequestID = UUID().uuidString
            UserDefaults.standard.set(walkRequestID, forKey: "alicia.walkRequestID")
            episodeError = receipt.message ?? "The reflection wasn't accepted. Your words are still here to edit."
            return false
        }
        pendingWalkSave = nil
        let recordedID = pending["recording_id"] ?? walkRecordingID
        if voiceArchive.recording(recordedID) != nil {
            voiceArchive.addTranscript(text, kind: "submitted", to: recordedID)
            Task { await syncVoiceArchive() }
        }
        // A walk is not a chat turn (2026-09-21). Hector: "When I do walks with
        // Alicia, I'm not expecting to see them in our chat conversation." The
        // backend keeps walks out of /api/history; appending one here would
        // put it in the chat anyway until the next reload.
        // Never erase words that arrived after the submitted snapshot.
        if walkDraft.trimmingCharacters(in: .whitespacesAndNewlines) == text { walkDraft = "" }
        walkRequestID = UUID().uuidString
        walkRecordingID = ""
        UserDefaults.standard.set(walkRequestID, forKey: "alicia.walkRequestID")
        thinkingMode = "idle"
        episodeError = ""
        if closeOnSuccess { showWalk = false; selectedSection = .mind }
        await refreshEpisodeDay()
        awaitEpisodeFrame()
        return true
    }

    /// Positive, continuous AVPlayer progress; seeks/stalls/paused time do not count.
    func observeEpisodePlayback(label: String, position: Double, rate: Double = 1) {
        guard !label.isEmpty, position.isFinite else { return }
        let clock = ProcessInfo.processInfo.systemUptime
        if playbackLabel != label || playbackClock == 0 {
            playbackLabel = label
            playbackPosition = position
            playbackClock = clock
            playbackAccumulated = 0
            enqueuePlayback("playing", label: label, position: position)
            return
        }
        let elapsed = clock - playbackClock
        let advanced = position - playbackPosition
        playbackClock = clock
        playbackPosition = position
        if elapsed > 0, elapsed < 3, advanced > 0, advanced <= elapsed * max(1, rate) + 1 {
            playbackAccumulated += elapsed
            if lastObservedPlayback?.episode_id != label || Date.now.timeIntervalSince(lastObservedPlayback?.date ?? .distantPast) >= 15 {
                let receipt = EpisodePlaybackReceipt(episode_id: label, observed_at: ISO8601DateFormatter().string(from: .now))
                lastObservedPlayback = receipt
                if let data = try? JSONEncoder().encode(receipt) {
                    UserDefaults.standard.set(data, forKey: "alicia.lastObservedPlayback")
                }
            }
        }
        if playbackAccumulated >= 15 {
            enqueuePlayback("progress", label: label, position: position,
                            played: playbackAccumulated)
            playbackAccumulated = 0
        }
    }

    func flushEpisodePlayback(ended: Bool = false) {
        guard !playbackLabel.isEmpty else { return }
        if playbackAccumulated > 0 || ended {
            enqueuePlayback(ended ? "finished" : "progress", label: playbackLabel,
                            position: playbackPosition, played: playbackAccumulated)
        }
        playbackAccumulated = 0
        playbackClock = 0
    }

    private func enqueuePlayback(_ action: String, label: String, position: Double, played: Double = 0) {
        playbackOutbox.append(["action": action, "episode_id": label,
                               "position_ms": Int(position * 1000), "played_ms": Int(played * 1000),
                               "event_id": UUID().uuidString, "observed_at": ISO8601DateFormatter().string(from: .now)])
        UserDefaults.standard.set(playbackOutbox, forKey: "alicia.playbackOutbox")
        Task { await flushPlaybackOutbox() }
    }

    private func flushPlaybackOutbox() async {
        guard !playbackFlushing else { return }
        playbackFlushing = true
        defer { playbackFlushing = false }
        while let first = playbackOutbox.first {
            guard let receipt = await service.episodeAction(first) else {
                episodeError = "The episode hasn't synced to Alicia yet. Your choice and listening are kept here for retry."
                return
            }
            if !receipt.ok {
                guard receipt.retryable == false else {
                    episodeError = receipt.error ?? "The episode hasn't synced. I'll retry when connected."
                    return
                }
                // Keep a rejected receipt locally for inspection, but let a new
                // valid choice proceed. Uncertain deliveries stay in the outbox.
                var rejected = UserDefaults.standard.array(forKey: "alicia.rejectedEpisodeReceipts") as? [[String: Any]] ?? []
                rejected.append(first.merging(["error": receipt.error ?? "Rejected"]) { _, new in new })
                UserDefaults.standard.set(rejected, forKey: "alicia.rejectedEpisodeReceipts")
                playbackOutbox.removeFirst()
                UserDefaults.standard.set(playbackOutbox, forKey: "alicia.playbackOutbox")
                episodeError = receipt.error ?? "That episode is unavailable. Choose another in Studio."
                if first["action"] as? String == "selected", pendingEpisodeChoice == nil {
                    episodeDay = nil
                    episodeChoiceNeedsRefresh = true
                }
                if let fresh = await service.episodeDay(day: "") { acceptEpisodeDay(fresh) }
                continue
            }
            playbackOutbox.removeFirst()
            UserDefaults.standard.set(playbackOutbox, forKey: "alicia.playbackOutbox")
            if ["selected", "playing"].contains(first["action"] as? String ?? "") {
                if let day = receipt.day { acceptEpisodeDay(day) }
                episodeError = ""
                awaitEpisodeFrame()
            }
        }
        if episodeChoiceNeedsRefresh { await refreshEpisodeDay() }
    }

    // MARK: Afternoon and Evening with Alicia on Us (CL-20261126-us-day-episodes)

    var dayEpisodes: [DayEpisode] = []
    var dayEpisodesRefreshing = false

    func refreshDayEpisodes() async {
        guard !dayEpisodesRefreshing else { return }
        dayEpisodesRefreshing = true
        defer { dayEpisodesRefreshing = false }
        if let fresh = await service.dayEpisodes() { acceptDayEpisodes(fresh) }
    }

    func acceptDayEpisodes(_ value: DayEpisodes) { dayEpisodes = value.episodes }

    var currentDayEpisodeID: String? {
        guard let id = reader.current?.stableID, id.hasPrefix("day:") else { return nil }
        return String(id.dropFirst("day:".count))
    }

    var playingDayEpisodeID: String? { reader.isSpeaking ? currentDayEpisodeID : nil }

    /// The same reading as its Studio playlist item (`day:<id>`), so starting it
    /// in one place and pausing it in the other is one reading. The morning's
    /// BriefingStage and steering stay the morning's own.
    func toggleDayEpisode(_ episode: DayEpisode) {
        guard episode.hasPlayableAudio, let url = URL(string: episode.audio_url) else { return }
        readAloud(Readable(title: episode.title, body: episode.text, kind: "note",
            speechChunks: episode.speechChunks.isEmpty ? [SpeechChunk(url: url, duration: episode.duration)] : episode.speechChunks,
            speechDuration: episode.duration, stableID: episode.readingID))
    }

    // MARK: playlists — the listening queues (Studio)

    var morningBriefing: MorningBriefing?
    func saveBriefingFeedback(_ mutation: BriefingFeedbackMutation) async -> BriefingFeedbackResult? {
        let result = await service.briefingFeedback(mutation)
        if result?.ok == true { await refreshMorningBriefing() }
        return result
    }
    var morningBriefingRefreshing = false
    var morningPlaylistID: String?

    func refreshMorningBriefing() async {
        guard !morningBriefingRefreshing else { return }
        morningBriefingRefreshing = true
        defer { morningBriefingRefreshing = false }
        if let fresh = await service.morningBriefing() { morningBriefing = fresh }
    }

    // MARK: the study's weekly note (CL-20261023-study-note-card)

    var studyNote: StudyNoteStatus?

    func refreshStudyNote() async {
        guard let fresh = await service.studyNote() else { return }
        studyNote = fresh.isUsable ? fresh : nil
    }

    /// Sends his words with their receipt. Only a save the Mac confirms lets
    /// the phone forget them; anything else keeps the draft and its receipt
    /// for a retry.
    func saveStudyNote(_ draft: inout StudyNoteDraft) async -> StudyNoteSave {
        let receipt = draft.receipt()
        StudyNoteDrafts.store(draft)
        let result = await service.saveStudyNote(draft.body(requestID: receipt))
        if case .saved = result {
            StudyNoteDrafts.clear(week: draft.week)
            await refreshStudyNote()
        }
        return result
    }

    var currentMorningBriefingID: String? {
        guard let id = reader.current?.stableID, id.hasPrefix("morning:") else { return nil }
        return String(id.dropFirst("morning:".count))
    }

    var playingMorningBriefingID: String? { reader.isSpeaking ? currentMorningBriefingID : nil }

    func toggleMorningBriefing(_ briefing: MorningBriefing) {
        guard briefing.hasPlayableAudio, let url = URL(string: briefing.audio_url) else { return }
        if briefing.isSteerable {
            // Segment-aware playback; the legacy single track stays for older payloads.
            configureRemoteCommandsOnce()
            if briefingSteering.isCurrent(reader), briefingSteering.briefing?.id == briefing.id { reader.toggle(); return }
            briefingSteering.play(briefing)
            showBriefingStage = true
            return
        }
        let starting = reader.current?.stableID != "morning:" + briefing.id
        readAloud(Readable(title: briefing.title, body: briefing.text, kind: "note",
            speechChunks: briefing.speechChunks.isEmpty ? [SpeechChunk(url: url, duration: briefing.duration)] : briefing.speechChunks,
            speechDuration: briefing.duration, stableID: "morning:" + briefing.id))
        if starting { showBriefingStage = true }
    }

    func openMorningPlaylist(_ id: String) {
        morningPlaylistID = id
        selectedSection = .studio
    }

    /// Her weekly mind note. Empty string means she had nothing citable this
    /// week — the view renders nothing, never a placeholder.
    var mindNote: String = ""

    var playlists: [Playlist] = []

    func loadPlaylists() async {
        playlists = await service.playlists()
    }

    /// Play a whole queue from a position. This is the driving/walking path:
    /// press once, then the phone goes in a pocket.
    func playPlaylist(_ playlist: Playlist, from index: Int = 0) {
        configureRemoteCommandsOnce()
        if playlist.readables.indices.contains(index),
           let label = playlist.readables[index].episodeID,
           let track = track(forLabel: label) { chooseEpisode(track) }
        reader.play(queue: playlist.readables, from: index,
                    playlist: playlist.name)
    }

    /// Every mutation goes through here: the backend returns the whole
    /// refreshed shelf, so there is no local copy to drift.
    @discardableResult
    private func playlistAction(_ action: String,
                                _ body: [String: Any]) async -> Bool {
        guard let updated = await service.playlistAction(action, body: body) else {
            return false
        }
        playlists = updated
        return true
    }

    func createPlaylist(named name: String) async {
        await playlistAction("create", ["name": name])
    }

    func renamePlaylist(_ id: String, to name: String) async {
        await playlistAction("rename", ["playlist_id": id, "name": name])
    }

    func deletePlaylist(_ id: String) async {
        await playlistAction("delete", ["playlist_id": id])
    }

    func addToPlaylist(_ id: String, synthesis: FeaturedSynthesis) async {
        await playlistAction("add", [
            "playlist_id": id, "id": synthesis.pinID, "kind": "synthesis",
            "title": synthesis.title, "body": synthesis.body,
            "source": synthesis.date,
        ])
    }

    /// Queue a podcast episode. Unlike a synthesis this needs no voicing —
    /// the wav already exists, so it carries its own URL and plays at once.
    func addEpisodeToPlaylist(_ id: String, track: Track) async {
        await playlistAction("add", [
            "playlist_id": id, "id": track.playlistItemID, "kind": "episode",
            "title": track.title, "source": track.label ?? "",
            "duration": track.duration,
            "audio_url": track.fileName ?? "",
        ])
    }

    func removeFromPlaylist(_ id: String, itemID: String) async {
        await playlistAction("remove", ["playlist_id": id, "id": itemID])
    }

    func reorderPlaylist(_ id: String, order: [String]) async {
        await playlistAction("reorder", ["playlist_id": id, "order": order])
    }

    /// Which playlists already hold this piece — drives the picker's ticks.
    func playlistsHolding(_ itemID: String) -> Set<String> {
        Set(playlists.filter { p in p.items.contains { $0.id == itemID } }
                     .map(\.id))
    }

    /// True once the sample seed has been replaced by her real proactive
    /// feed — never clobber a conversation in progress on refresh.
    private var liveTimelineSeeded = false

    func load() async {
        Task { await refreshPresence() }
        Task { await refreshMorningBriefing() }
        Task { await refreshDayEpisodes() }
        Task { await refreshStudyNote() }
        briefingSteering.flush()
        Task { await collaboration.load() }
        Task { await refreshVoiceArchive() }
        let messagesAtStart = messages.map(\.id)
        async let day = service.episodeDay(day: "")
        async let history = service.conversationHistory()
        async let t = service.thoughts()
        async let tr = service.tracks()
        async let g = service.gallery()
        // Diagnostic projection is slower than the conversation/library reads.
        // It must never gate those rooms' first useful update.
        Task { if let fresh = await service.health() { health = fresh } }
        // v29: 6 starved the Dialogue — the backend sends ~9/day and the
        // feed is capped at 100 server-side; 30 gives real history.
        async let p = service.proactive(limit: 30)
        async let m = service.modeState()
        async let sy = service.syntheses()
        async let hc = service.homeContext()
        async let pls = service.playlists()
        if let fresh = await day { acceptEpisodeDay(fresh) }
        if let transcript = await history, !isStreaming, messages.map(\.id) == messagesAtStart {
            reconcileCompletedChatDrafts(transcript)
            messages = transcript.messages.map(historyMessage)
        }
        Task { await flushPlaybackOutbox() }
        // Keep-last-known: nil means the fetch FAILED (network/auth/decode)
        // — never wipe a populated tab over one bad refresh. A non-nil
        // empty array is a real "backend has nothing" and does overwrite.
        // Empty is a real answer here (nothing citable this week), so it
        // overwrites — unlike the keep-last-known arrays below.
        if let fresh = await t { thoughts = fresh }
        if let fresh = await tr { tracks = fresh }
        if let fresh = await g { gallery = fresh }
        let freshHome = await hc
        if let freshHome { homeContext = freshHome }
        // Keep-last-known, same rule: a failed orbit fetch must not empty
        // the Us tab (v30).
        (thinkingMode, walkWords) = await m
        let shelf = await sy
        if !shelf.isEmpty { syntheses = shelf }
        // Same keep-last-known rule: a failed fetch must not empty Studio's
        // shelf of queues he built.
        let queues = await pls
        if !queues.isEmpty { playlists = queues }
        if thinkerNetwork == nil {
            thinkerNetwork = await service.thinkers()
        }
        publishWidgetCache(hasFreshData: episodeDay != nil)
        Task { await refreshEpisodeThinkers() }
        let pro = await p
        if !pro.isEmpty {
            proactiveFeed = pro
            ProactiveNotifier.markSeen(pro)

        }
    }

    private static func historyDate(_ text: String) -> Date {
        BodyCapture.instant(text)
    }

    // MARK: home-screen widget
    /// The widget reads a shared app-group cache — no network of its own.
    /// Refresh it (and the timelines) whenever the app loads fresh data.
    /// `hasFreshData` stamps `widget.cachedAt` only when this load actually
    /// got live content, so the widget can dim week-old words instead of
    /// presenting them as today's.
    private func publishWidgetCache(hasFreshData: Bool) {
        // Mock mode must never write sample content into the REAL
        // home-screen widget of a live install.
        guard !isMock else { return }
        guard let shared = UserDefaults(suiteName: "group.com.myalicia.app") else { return }
        if let day = episodeDay, let episode = day.episode {
            shared.set("With you today", forKey: "widget.greeting")
            shared.set(episode.title.strippedEmojis, forKey: "widget.featuredTitle")
            shared.set(day.focus.strippedEmojis, forKey: "widget.note")
            shared.set("", forKey: "widget.quote")
            shared.set(episode.id, forKey: "widget.todayLabel")
            shared.set(episode.title.strippedEmojis, forKey: "widget.todayTitle")
            shared.set(day.focus.strippedEmojis, forKey: "widget.context")
            shared.set(day.probes.first?.question.strippedEmojis ?? "What stayed with you?", forKey: "widget.carry")
        } else {
            for key in ["greeting", "featuredTitle", "note", "quote", "todayLabel", "todayTitle", "context", "carry"] {
                shared.removeObject(forKey: "widget." + key)
            }
        }
        if hasFreshData {
            shared.set(Date().timeIntervalSince1970, forKey: "widget.cachedAt")
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: live proactive polling
    // While the app runs, check her feed every minute: new items join the
    // timeline as whispers, update the Us card, and post a banner. This is
    // what makes her feel PRESENT on the phone — BG refresh alone (see
    // ProactiveNotifier) fires far too rarely on a dev-signed build.
    private var proactivePoll: Task<Void, Never>?

    func startProactivePolling() {
        proactivePoll?.cancel()
        proactivePoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.pollProactive()
            }
        }
    }

    func stopProactivePolling() {
        proactivePoll?.cancel()
        proactivePoll = nil
    }

    private func pollProactive() async {
        await refreshPresence()
        await collaboration.load()
        await refreshEpisodeDay()
        await flushPlaybackOutbox()
        let fresh = await service.proactive(limit: 30)
        guard !fresh.isEmpty else { return }
        let known = Set(proactiveFeed.map(\.id))
        let new = fresh.filter { !known.contains($0.id) }
        proactiveFeed = fresh
        guard !new.isEmpty else { return }
        ProactiveNotifier.markSeen(fresh)
    }

    // MARK: Talk
    /// Whether Alicia's replies also arrive as voice notes.
    var voiceReplies = UserDefaults.standard.bool(forKey: "alicia.voiceReplies") {
        didSet { UserDefaults.standard.set(voiceReplies, forKey: "alicia.voiceReplies") }
    }

    // Thinking modes (walk/drive) — shared state machine with Telegram.
    var thinkingMode = "idle"
    var walkWords = 0
    /// Live greeting for the Us page (nil → time-of-day fallback).
    var greeting: String?
    /// Her recent proactive messages — Us reply card + Alicia-tab detail.
    var proactiveFeed: [ProactiveMessage] = []
    /// The synthesis of the day (Us page reading card).
    var featured: FeaturedSynthesis?
    /// Quote of the moment (Us page; rotates thrice daily).
    var quote: (text: String, author: String)?
    /// Live loop state per voice from /api/archetypes (empty offline).
    var archetypeStats: [ArchetypeStat] = []
    /// What she knows of Hector — three horizons (Us page eye card).
    var knowing: KnowingState?
    /// The Knowledge tab's synthesis shelf + thinker network.
    var syntheses: [FeaturedSynthesis] = []
    var thinkerNetwork: ThinkerNetwork?
    /// Deep link into the Knowledge tab's thinker detail.
    var pendingThinker: String?
    /// A thinker sheet presented IN PLACE (v27) — tapping a thinker on the
    /// home screen opens them right there instead of yanking to Knowledge.
    var presentThinker: Thinker?

    /// Resolve + present a thinker wherever you are. v29: NEVER a dead
    /// end — exact match, then folded (case/diacritic-blind) match, then a
    /// synthesized sheet (portrait + wiki extract + share still work) for
    /// episode thinkers who aren't in the curated network yet (Bhagavad
    /// Gita, Dogen, Shinran... — 17 such names in current shownotes).
    func showThinker(named name: String) {
        let all = thinkerNetwork?.thinkers ?? []
        if let t = all.first(where: { $0.name == name }) {
            presentThinker = t
            return
        }
        let folded = name.inkFolded
        if let t = all.first(where: { $0.name.inkFolded == folded }) {
            presentThinker = t
            return
        }
        presentThinker = Thinker(
            name: name, anchor: false,
            tagline: "from today's episode — not yet in the master map",
            themes: [], works: "", relation: "", related: nil)
    }
    /// Which room the Knowledge tab shows: 0 = the shelf, 1 = the thinkers.
    var knowledgeSegment = 0
    /// The whole arc since her birth (fetched when the sheet opens).
    var timeline: [TimelineDay] = []

    // MARK: the loops (Us tab home context)
    /// Season arc → episode trail → today's episode → knowledge cards.
    var homeContext: HomeContext?
    /// The live orbit of what we actually talk about (`/api/context`).
    var sharedContext: SharedContext?
    // Hector's context graph and what Us elevates from it. Last-known data
    // survives a failed fetch; the error is shown only when nothing is held.
    var contextGraph: ContextGraph?
    var contextElevation: ContextElevation?
    var contextArrangement: ContextArrangement?
    /// The arrangement only when it is about the day and the episode Us is
    /// showing. The backend withholds an incompatible arrangement's groups
    /// while it prepares the next one; this is the same rule on this side, so
    /// a previous episode's items can never be read as what is around him now.
    var currentContextArrangement: ContextArrangement? {
        guard let day = episodeDay, let a = contextArrangement,
              a.isCurrent(day: day.date, episodeID: day.episode?.id ?? "") else { return nil }
        return a
    }
    var contextGraphError = ""
    /// Her morning/evening self-reflections (`/api/reflections`).
    var reflections: [Reflection] = []

    /// Verdicts already given this run (card id → verdict), persisted so a
    /// relaunch doesn't re-ask for cards he already judged today.
    var cardVerdicts: [String: String] =
        (UserDefaults.standard.dictionary(forKey: "alicia.cardVerdicts")
            as? [String: String]) ?? [:]

    /// Verdict on one knowledge card — optimistic UI, then the backend
    /// (card-ordering weights + shared daily signal). A follow-up why note
    /// re-posts the same verdict carrying the note.
    func giveCardFeedback(_ card: HomeContext.Card, verdict: String,
                          note: String = "") {
        cardVerdicts[card.id] = verdict
        // Card ids embed the episode label, so old entries go stale, not
        // wrong — prune to keep the defaults dictionary small.
        if cardVerdicts.count > 200 { cardVerdicts = [card.id: verdict] }
        UserDefaults.standard.set(cardVerdicts, forKey: "alicia.cardVerdicts")
        Task {
            _ = await service.cardFeedback(cardID: card.id, kind: card.kind,
                                           verdict: verdict, note: note)
        }
    }

    /// The playable track for an episode label ("S11E08"), if the library
    /// has it — bridges today's-episode card to the Studio player.
    func track(forLabel label: String) -> Track? {
        tracks.first(where: { $0.label == label })
    }

    // MARK: pins (v26)
    /// Held items live in homeContext.pinned (backend-persisted); this
    /// mirrors ids for O(1) mark rendering.
    var pinnedIDs: Set<String> {
        Set((homeContext?.pinned ?? []).map(\.id))
    }

    func isPinned(_ id: String) -> Bool { pinnedIDs.contains(id) }

    /// Toggle a pin — optimistic locally, persisted by the backend, and
    /// (on pin) recorded as interest in her model of Hector.
    func togglePin(id: String, kind: String, title: String,
                   body: String = "", thinker: String = "",
                   source: String = "") {
        let pinning = !isPinned(id)
        let card = HomeContext.Card(
            id: id, kind: kind, title: title, body: body, thinker: thinker,
            tagline: "", themes: [], source: source, badge: "held")
        if homeContext == nil {
            homeContext = HomeContext(season: nil, trail: [], today: nil,
                                      cards: [], pinned: [], contextLine: "")
        }
        if pinning {
            homeContext?.pinned.removeAll { $0.id == id }
            homeContext?.pinned.insert(card, at: 0)
        } else {
            homeContext?.pinned.removeAll { $0.id == id }
        }
        Task {
            _ = await service.pin(action: pinning ? "pin" : "unpin",
                                  id: id, kind: kind, title: title,
                                  body: body, thinker: thinker, source: source)
        }
    }

    func togglePin(card: HomeContext.Card) {
        togglePin(id: card.id, kind: card.kind, title: card.title,
                  body: card.body, thinker: card.thinker, source: card.source)
    }

    func loadTimeline() async {
        if timeline.isEmpty {
            timeline = await service.timeline()
        }
    }

    /// Thinkers mentioned in the shownotes of the active/suggested episode
    /// — the knowledge currently in Hector's ears.
    var episodeThinkers: [Thinker] = []

    func refreshEpisodeThinkers() async {
        guard let net = thinkerNetwork else { return }
        guard let track = nowPlaying ?? suggestedTracks.first else { return }
        let notes = await episodeNotes(for: track)
        guard !notes.isEmpty else { episodeThinkers = []; return }
        let lower = notes.lowercased()
        episodeThinkers = net.thinkers.filter { t in
            let last = t.name.split(separator: " ").last.map(String.init) ?? t.name
            return last.count > 3 && lower.contains(last.lowercased())
        }
        .prefix(3).map { $0 }
    }

    /// Voices ranked by the REAL loop when the backend answers (7-day
    /// attributions, effectiveness tiebreak); falls back to counting the
    /// local proactive feed in mock/offline mode.
    var rankedArchetypes: [(name: String, count: Int)] {
        if !archetypeStats.isEmpty {
            return archetypeStats.map { (name: $0.name, count: $0.count) }
        }
        var counts: [String: Int] = [:]
        for m in proactiveFeed where !m.archetype.isEmpty {
            counts[m.archetype.lowercased(), default: 0] += 1
        }
        for t in thoughts where Archetypes.all[t.tag.lowercased()] != nil {
            counts[t.tag.lowercased(), default: 0] += 1
        }
        return Archetypes.order
            .map { (name: $0, count: counts[$0] ?? 0) }
            .sorted { $0.count > $1.count }
    }

    /// Landing multiplier for a voice ("1.09×"), when the loop has one.
    func effectiveness(of name: String) -> Double? {
        archetypeStats.first(where: { $0.name == name.lowercased() })?.effectiveness
    }

    /// Today's listening: her active pick first, then the next unheard
    /// episodes of the newest season.
    var suggestedTracks: [Track] {
        var out: [Track] = []
        if let pick = tracks.first(where: { $0.mood.contains("today's pick") }) {
            out.append(pick)
        }
        for t in tracks where !out.contains(t) {
            out.append(t)
            if out.count >= 3 { break }
        }
        return Array(out.prefix(3))
    }

    /// Deep link: jump to Studio and start the episode.
    func playFromHome(_ track: Track) {
        selectedSection = .studio
        play(track)
    }
    /// Programmatic tab switching (Dialogue chips → Alicia tab).
    var selectedSection: AppSection = .us {
        didSet {
            if selectedSection != .dialogue { dialogueOrigin = selectedSection }
            presenceField.enter(selectedSection)
        }
    }
    /// One body behind every room, moved by her awareness (PresenceField.swift).
    let presenceField = PresenceField()

    func refreshPresence() async {
        guard !isMock, let reading = await service.presence() else { return }
        if reading != presenceField.awareness { presenceField.receive(reading) }
    }
    var dialogueOrigin: AppSection = .us
    var composerDrafts = ComposerDrafts()
    var privateBodyMessages: [Message] = []
    var privateBodySending = false
    var composerSection: AppSection { selectedSection == .dialogue ? ((collaboration.dialogueContext != nil || answeringAskID != nil) ? .us : dialogueOrigin) : selectedSection }
    /// Every captured context picks up where he was, if he has granted it.
    /// A reflection recorded in Seattle reads differently from the same words
    /// at home, and that is exactly the awareness he asked for.
    func surfaceContext() -> SurfaceContext {
        let names: [AppSection: String] = [.us: "us", .knowledge: "mind", .body: "body", .mind: "alicia", .studio: "studio", .dialogue: "dialogue"]
        return SurfaceContext(section: names[composerSection] ?? "dialogue", captured_at: voiceTimestamp(),
            episode_id: [.us, .studio].contains(composerSection) ? episodeDay?.episode?.id ?? "" : "",
            place: PlaceTracker.shared.wire)
    }
    func sendPrivateBody(_ text: String, recordingID: String = "") {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !privateBodySending else { return }
        if !recordingID.isEmpty { voiceArchive.addTranscript(clean, kind: "submitted", to: recordingID) }
        privateBodyMessages.append(Message(sender: .me, text: clean, recordingID: recordingID.isEmpty ? nil : recordingID))
        privateBodySending = true
        Task {
            defer { privateBodySending = false }
            let result = await bodyStore.ask(clean)
            privateBodyMessages.append(Message(sender: .alicia, text: result?.text ?? "A private answer is unavailable. Your question stayed in the private Body lane."))
        }
    }
    var workEpisode: Track?

    /// True from the moment a reply is asked for until the stream ends.
    /// Dialogue's presence reads this to show her *thinking* — the one place
    /// in the app where "she is working right now" is literally true.
    private(set) var isStreaming = false
    /// The Mac has durably received the send now in progress.
    private(set) var sendReceived = false
    /// Which proactive card the Alicia tab should scroll to on arrival
    /// (set by a Dialogue whisper tap; cleared after the scroll).
    var pendingMindFocusID: String?
    /// The Dialogue composer owns the keyboard. Kept for the Dialogue tab's
    /// own field; since v39 nothing steps aside for it — the tab bar and the
    /// composer band are permanent, and typing happens in `showConversation`.
    var composerFocused = false

    /// Writing to her, as a layer over whatever section he is on. The sheet
    /// carries `surfaceContext()` in with it and hands the page back on close,
    /// which is why this is a presentation flag rather than a tab.
    var showConversation = false

    /// The most recent reflection that is waiting on him, if any.
    ///
    /// A reflection sitting in a list he never opens is a reflection he lost —
    /// which is exactly what "Queued on your Mac" produced. The composer band
    /// carries this, so wherever he is, the app can say the one true sentence
    /// about where his words are.
    var reflectionNeedingYou: VoiceRecording? {
        voiceArchive.recordings
            .filter { !$0.deleted && !$0.isPrivateBody && $0.stage.needsYou && !$0.isMisfire }
            .max(by: { voiceDate($0.context.started_at) < voiceDate($1.context.started_at) })
    }

    /// The last thing he sent her, for the short while after he sent it. This
    /// answers "did I already send it?" without him going to look.
    var recentlySentReflection: VoiceRecording? {
        voiceArchive.recordings
            .filter { !$0.deleted && !$0.isPrivateBody && $0.stage == .sent }
            .max(by: { voiceDate($0.context.started_at) < voiceDate($1.context.started_at) })
    }

    /// A recording he asked to look at from anywhere. RootView presents it,
    /// so the way back to his own words does not depend on which tab he is on.
    /// Wrapped rather than a bare id because `sheet(item:)` needs an identity
    /// and String should not be given one globally.
    struct ReviewedRecording: Identifiable, Equatable { let id: String }
    var reviewRecording: ReviewedRecording?

    /// The section the conversation layer was opened from, frozen at the moment
    /// it opens. The sheet deliberately does not derive this from live state:
    /// its draft binding decides which section a keystroke is *filed under*,
    /// and a sheet that is being dismissed can be re-evaluated after the tab
    /// has already moved. Freezing it here costs nothing and removes the
    /// question entirely.
    private(set) var conversationContext = SurfaceContext(section: "us", captured_at: "")

    /// The whole arc, and her current picture of him — for OurArcView, which
    /// the Us title opens. Through the store because views do not touch the
    /// network; kept as plain reads because this surface shows state, it does
    /// not own any.
    /// Share one authenticated probe and home reload between automatic and
    /// explicit retries. A failed probe cannot turn idle fallback into success.
    func reprobeConnection() async {
        if let task = connectionRecoveryTask { await task.value; return }
        let task = Task { [weak self] in
            guard let self, await self.service.probeConnection() else { return }
            async let mode: Void = self.refreshIntelligenceMode()
            // Recovery owns fresh reads even if an older page load is still
            // waiting. Do not skip a recovered reading behind its busy flag.
            async let briefing = self.service.morningBriefing()
            async let episode = self.service.episodeDay(day: "")
            async let days = self.service.dayEpisodes()
            let (_, freshBriefing, freshEpisode, freshDays) = await (mode, briefing, episode, days)
            if let freshBriefing { self.morningBriefing = freshBriefing }
            if let freshEpisode { self.acceptEpisodeDay(freshEpisode) }
            if let freshDays { self.acceptDayEpisodes(freshDays) }
        }
        connectionRecoveryTask = task
        await task.value
        connectionRecoveryTask = nil
    }

    func ourArc() async -> [TimelineDay] { await service.timeline() }
    func herPictureOfYou() async -> ContextEnrichment? { await service.contextEnrichment(replyID: "") }

    /// Tapping the Us title. A presentation flag rather than a route, because
    /// the arc is something he looks at and closes, not somewhere he goes.
    var showArc = false

    func openConversation(workContext: WorkDialogueContext? = nil) {
        // A room's composer starts about that room. Only Discuss this
        // explicitly attaches a prepared passage; old persisted targets must
        // not block unrelated messages from Studio or another section.
        collaboration.dialogueContext = workContext
        conversationContext = surfaceContext()
        showConversation = true
    }

    var isWalking: Bool { thinkingMode == "walk" }

    /// Start or end a walk. Her acknowledgment lands in the timeline.
    func toggleWalk() {
        Task {
            let action = isWalking ? "end_walk" : "start_walk"
            if let message = await service.modeAction(action, topic: "") {
                messages.append(Message(sender: .alicia, text: message))
            }
            (thinkingMode, walkWords) = await service.modeState()
        }
    }

    // MARK: answering her asks (v23)
    /// When set, the Dialogue composer is answering one of her explicit
    /// asks: the next send routes through /api/reply with this proactive
    /// id — landing as Tier-3 capture + circulation attribution, exactly
    /// like answering her on Telegram — instead of opening a fresh chat
    /// turn.
    var answeringAskID: String?
    var answeringAskExcerpt: String = ""

    func beginAnswering(_ message: Message) {
        guard let pid = message.proactiveID else { return }
        collaboration.dialogueContext = nil
        answeringAskID = pid
        answeringAskExcerpt = String(
            message.text.strippedLeadingEmoji.prefix(70))
    }

    func cancelAnswering() {
        answeringAskID = nil
        answeringAskExcerpt = ""
    }

    func send(_ text: String, recordingID: String = "", surfaceContext: SurfaceContext? = nil,
              completion: @escaping (Bool) -> Void = { _ in }) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isStreaming, !episodeChoiceSyncing else { completion(false); return }
        noteContextActivity()
        if !recordingID.isEmpty {
            voiceArchive.addTranscript(clean, kind: "submitted", to: recordingID)
            Task { await syncVoiceArchive() }
        }
        if let askID = answeringAskID {
            let episodeID = voiceArchive.recording(recordingID)?.context.episode_id ?? ""
            messages.append(Message(sender: .me, text: clean, recordingID: recordingID.isEmpty ? nil : recordingID))
            isStreaming = true
            Task {
                defer { isStreaming = false }
                let reply = await service.reply(proactiveID: askID, text: clean, recordingID: recordingID, episodeID: episodeID, surfaceContext: surfaceContext)
                if let reply, !reply.isEmpty {
                    if answeringAskID == askID { cancelAnswering() }
                    messages.append(Message(sender: .alicia, text: reply))
                    completion(true)
                } else {
                    messages.append(Message(
                        sender: .alicia,
                        text: "", deliveryFailure: .interrupted))
                    completion(false)
                }
            }
            return
        }
        let pending: PendingChatSend
        do {
            pending = try chatOutbox.reserve(text: clean, recordingID: recordingID, voice: voiceReplies,
                workContext: collaboration.dialogueContext, surfaceContext: surfaceContext)
        } catch {
            messages.append(Message(sender: .alicia, text: "", deliveryFailure: .init(
                message: "The pending send could not be saved on this phone. Your draft is kept; no message was sent.", definitelyRejected: true)))
            completion(false)
            return
        }
        let workContext = pending.workContext
        let key = SHA256.hash(data: Data(clean.utf8)).map { String(format: "%02x", $0) }.joined()
        let requestID = pending.requestID
        pendingSendRequestIDs[key] = "\(requestID)|\(Date().timeIntervalSince1970)"
        let idx: Int
        if let previous = messages.lastIndex(where: { $0.sender == .alicia && $0.chatRequestID == requestID }) {
            idx = previous
            messages[idx].deliveryFailure = nil
            messages[idx].text = ""
        } else {
            messages.append(Message(sender: .me, text: pending.text, recordingID: recordingID.isEmpty ? nil : recordingID,
                workContext: workContext, chatRequestID: requestID))
            idx = messages.count
            messages.append(Message(sender: .alicia, text: "", workContext: workContext, chatRequestID: requestID))
        }
        isStreaming = true
        sendReceived = false
        Task {
            var received = false
            var confirmed = false
            var finished = false
            var failure: ChatDeliveryFailure?
            do {
                // `defer` rather than a trailing assignment: a thrown or cancelled
                // stream must not leave her looking permanently mid-thought.
                defer { isStreaming = false; sendReceived = false }
                for await event in service.stream(pending.text, voice: pending.voice, recordingID: pending.recordingID, workContext: workContext, surfaceContext: pending.surfaceContext, requestID: requestID) {
                    guard messages.indices.contains(idx) else { break }
                    switch event {
                    case .accepted(let identity):
                        guard UUID(uuidString: identity) == UUID(uuidString: requestID) else { continue }
                        received = true
                        sendReceived = true
                        if let section = pending.surfaceContext?.section {
                            composerDrafts.acknowledge(pending.text, for: section)
                        }
                    case .draft(let words):
                        messages[idx].text = words
                        messages[idx].isDraft = !words.isEmpty
                    case .token(let t):
                        if messages[idx].isDraft {
                            messages[idx].text = ""
                            messages[idx].isDraft = false
                        }
                        messages[idx].text += t
                    case .details(let id):
                        guard UUID(uuidString: id) == UUID(uuidString: requestID) else { continue }
                        confirmed = true
                        if let section = pending.surfaceContext?.section {
                            composerDrafts.acknowledge(pending.text, for: section)
                        }
                        messages[idx].replyID = id
                        chatOutbox.acknowledge(requestID)
                        pendingSendRequestIDs.removeValue(forKey: key)
                        if let workContext { collaboration.rememberDialogueContext(workContext, replyID: id) }
                    case .voice(let url): messages[idx].voiceURL = url
                    case .recovered(let receipt):
                        guard receipt.confirms(requestID) else { continue }
                        confirmed = true; finished = true; failure = nil
                        if let section = pending.surfaceContext?.section {
                            composerDrafts.acknowledge(pending.text, for: section)
                        }
                        messages[idx].isDraft = false
                        messages[idx].text = receipt.reply ?? ""
                        messages[idx].replyID = receipt.inspectable == true ? receipt.reply_id : nil
                        messages[idx].messageID = receipt.message_id
                        messages[idx].deliveryFailure = nil
                        pendingSendRequestIDs.removeValue(forKey: key)
                        chatOutbox.acknowledge(requestID)
                        if receipt.inspectable == true, let workContext, let id = receipt.reply_id {
                            collaboration.rememberDialogueContext(workContext, replyID: id)
                        }
                    case .failure(let problem):
                        failure = problem
                        if problem.definitelyRejected {
                            if received, let section = pending.surfaceContext?.section,
                               composerDrafts.text(for: section).isEmpty {
                                composerDrafts.set(pending.text, for: section)
                            }
                            pendingSendRequestIDs.removeValue(forKey: key)
                            chatOutbox.acknowledge(requestID)
                        }
                    case .done(let mid, _):
                        finished = true
                        if let section = pending.surfaceContext?.section {
                            composerDrafts.acknowledge(pending.text, for: section)
                        }
                        messages[idx].messageID = mid
                        chatOutbox.acknowledge(requestID)
                        pendingSendRequestIDs.removeValue(forKey: key)
                    }
                }
                // A draft that never became a reply is not something she said.
                if messages.indices.contains(idx), messages[idx].isDraft {
                    messages[idx].text = ""
                    messages[idx].isDraft = false
                }
                if let problem = failure ?? (!finished && !confirmed ? .interrupted : nil), messages.indices.contains(idx) {
                    messages[idx].deliveryFailure = (confirmed || (received && problem != .pending)) ? .replyInterrupted : problem
                }
                completion(confirmed || (finished && failure == nil))
                // During a walk the backend accumulates instead of chatting —
                // keep the word counter fresh.
                if isWalking { (thinkingMode, walkWords) = await service.modeState() }
            }
            await syncThoughtReturn()
        }
    }

    /// Saved public context for one particular reply.
    func replyInspection(_ replyID: String) async -> DialogueReview? {
        await service.dialogueReview(replyID: replyID)
    }

    func saveReplyReview(_ mutation: DialogueMutation) async -> DialogueMutationResult? {
        await service.dialogueReviewAction(mutation)
    }

    /// Shownotes markdown for an episode (Studio detail page).
    func episodeNotes(for track: Track) async -> String {
        guard let label = track.label else { return "" }
        return await service.episodeNotes(label: label)
    }

    /// React to one of Alicia's messages. Optimistic UI; the backend feeds
    /// chat replies into her reaction→archetype loop and proactive
    /// messages into their circulation entry.
    func react(to message: Message, with emoji: String) {
        guard let i = messages.firstIndex(where: { $0.id == message.id }) else { return }
        messages[i].reaction = emoji
        if let mid = message.messageID {
            Task { await service.react(messageID: mid, emoji: emoji) }
        } else if let pid = message.proactiveID {
            Task { await service.react(proactiveID: pid, emoji: emoji) }
        }
    }

    /// React to a proactive message directly by id (Alicia-tab cards that
    /// may not have a timeline twin).
    func reactToProactive(id: String, emoji: String) {
        if let i = messages.firstIndex(where: { $0.proactiveID == id }) {
            messages[i].reaction = emoji
        }
        Task { await service.react(proactiveID: id, emoji: emoji) }
    }

    /// Reply to a proactive message from the Us page. The backend lands it
    /// in every layer (Tier-3 capture, shared history, memory) and answers;
    /// the exchange also joins the Dialogue timeline.
    func replyToProactive(_ proactive: ProactiveMessage, text: String) async -> String? {
        let reply = await service.reply(proactiveID: proactive.id, text: text)
        messages.append(Message(sender: .me, text: text))
        if let reply, !reply.isEmpty {
            messages.append(Message(sender: .alicia, text: reply))
        }
        return reply
    }

    // Voice-note playback (separate from the Studio player so a voice note
    // never interrupts a podcast position).
    private var voicePlayer: AVPlayer?

    func playVoiceNote(_ url: URL) {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        voicePlayer = AVPlayer(url: url)
        voicePlayer?.play()
    }

    // MARK: Studio player
    // Real playback (AVPlayer) when the track carries a backend URL;
    // the simulated ticker remains the fallback for sample data.
    var isActuallyPlaying: Bool {
        isPlaying && player?.timeControlStatus == .playing && player?.currentItem?.status == .readyToPlay
    }
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?

    func play(_ track: Track, chooseTopic: Bool = true) {
        if chooseTopic { chooseEpisode(track) }
        let readingPosition = takePlaybackFromReader(for: track)
        // Re-tapping the current track (e.g. opening its detail page)
        // must not restart it from zero.
        if (nowPlaying?.id == track.id || (track.label != nil && nowPlaying?.label == track.label)), player != nil {
            if let readingPosition { seekStudio(to: readingPosition, track: track) }
            if !isPlaying { isPlaying = true; player?.play(); player?.rate = playbackRate }
            publishNowPlaying()
            return
        }
        flushEpisodePlayback()
        progress = 0
        nowPlaying = track
        isPlaying = true
        if let f = track.fileName, f.hasPrefix("http"), let url = URL(string: f) {
            startPlayer(url: url, at: readingPosition ?? 0)
        } else {
            stopPlayer()
            startTicker()
        }
    }

    private func takePlaybackFromReader(for track: Track) -> Double? {
        guard reader.isActive else { return nil }
        let sameEpisode = track.label != nil && reader.current?.episodeID == track.label
        let position = sameEpisode && reader.elapsed.isFinite ? reader.elapsed : nil
        reader.stop()
        return position
    }

    private func seekStudio(to seconds: Double, track: Track) {
        guard track.duration > 0, seconds.isFinite else { return }
        let target = max(0, min(seconds, track.duration))
        progress = target / track.duration
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    func togglePlay() {
        guard let track = nowPlaying else { return }
        if let readingPosition = takePlaybackFromReader(for: track) { seekStudio(to: readingPosition, track: track) }
        if !isPlaying { chooseEpisode(track) }
        if isPlaying { flushEpisodePlayback() }
        isPlaying.toggle()
        if let player {
            if isPlaying {
                player.play()
                player.rate = playbackRate
            } else {
                player.pause()
            }
        } else {
            isPlaying ? startTicker() : ticker?.cancel()
        }
        publishNowPlaying()
    }

    /// 1× → 1.5× → 2× → 1×.
    func cycleRate() {
        playbackRate = playbackRate >= 2.0 ? 1.0 : (playbackRate >= 1.5 ? 2.0 : 1.5)
        if isPlaying { player?.rate = playbackRate }
        publishNowPlaying()
    }

    /// Live scrub: the slider moves `progress` freely while the finger is
    /// down (the time observer stands back), then `commitScrub` seeks.
    func scrub(to fraction: Double) {
        isScrubbing = true
        progress = min(1, max(0, fraction))
    }

    func commitScrub() {
        flushEpisodePlayback()
        defer { isScrubbing = false }
        guard let player, let d = nowPlaying?.duration, d > 0 else { return }
        let target = progress * d
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        updateNowPlayingElapsed(target)
    }

    /// Jump ±15s (player bar's back/forward).
    func skip(_ delta: Double) {
        flushEpisodePlayback()
        guard let player, let d = nowPlaying?.duration, d > 0 else { return }
        let target = min(d, max(0, player.currentTime().seconds + delta))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        progress = target / d
        updateNowPlayingElapsed(target)
    }

    private func startPlayer(url: URL, at startPosition: Double = 0) {
        ticker?.cancel()
        stopPlayer()
        isScrubbing = false   // a scrub abandoned mid-switch froze the bar
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(url: url)
        // Long episodes over the tailnet: buffer generously and ride out
        // stalls instead of pausing forever (the "stopped around minute 10"
        // bug — a transient network dip mid-episode).
        item.preferredForwardBufferDuration = 60
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        stallObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.isPlaying, !self.reader.isActive else { return }
                // Nudge playback back into motion once the buffer refills.
                self.player?.playImmediately(atRate: self.playbackRate)
            }
        }
        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === p, !self.reader.isActive,
                      let d = self.nowPlaying?.duration, d > 0 else { return }
                guard !self.isScrubbing else { return }   // finger owns the bar
                self.progress = min(1, time.seconds / d)
                self.updateNowPlayingElapsed(time.seconds)
                if p.timeControlStatus == .playing, let label = self.nowPlaying?.label {
                    self.observeEpisodePlayback(label: label, position: time.seconds, rate: Double(self.playbackRate))
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === p, self.isPlaying, !self.reader.isActive else { return }
                self.flushEpisodePlayback(ended: true)
                self.next(chooseTopic: false)
            }
        }
        if startPosition > 0, let track = nowPlaying { seekStudio(to: startPosition, track: track) }
        p.play()
        p.rate = playbackRate
        configureRemoteCommandsOnce()
        publishNowPlaying()
    }

    // MARK: system now-playing (lock screen + Dynamic Island)
    // Publishing MPNowPlayingInfo while playing with the `audio` background
    // mode gives the system media UI — including the Dynamic Island — with
    // artwork-free metadata and working transport controls.
    private var remoteCommandsConfigured = false

    private func configureRemoteCommandsOnce() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        let center = MPRemoteCommandCenter.shared()
        // A reading and an episode never run at once, so whichever is live
        // owns the lock screen. The reader is checked first: it's the one
        // that just took the audio session.
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.reader.isActive {
                    if !self.reader.isSpeaking { self.reader.toggle() }
                    return
                }
                guard self.nowPlaying != nil else { return }
                if !self.isPlaying { self.togglePlay() }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.reader.isActive {
                    if self.reader.isSpeaking { self.reader.toggle() }
                    return
                }
                guard self.nowPlaying != nil else { return }
                if self.isPlaying { self.togglePlay() }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // v1.1, behind its setting: in the briefing, next track is Higher.
                if self.briefingSteering.handlesRemoteCommands { self.briefingSteering.steer(.higher, input: "remote_command"); return }
                guard self.reader.isActive else { self.next(); return }
                // In a playlist these are real track buttons — the steering
                // wheel controls have to move between pieces. Reading one
                // piece alone, there is nowhere to skip to but forward.
                self.reader.hasNext ? self.reader.next() : self.reader.skip(15)
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // v1.1: previous track is Lower.
                if self.briefingSteering.handlesRemoteCommands { self.briefingSteering.steer(.lower, input: "remote_command"); return }
                guard self.reader.isActive else { self.previous(); return }
                self.reader.queueItems.count > 1
                    ? self.reader.previous() : self.reader.skip(-15)
            }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            MainActor.assumeIsolated {
                guard let self,
                      let e = event as? MPChangePlaybackPositionCommandEvent
                else { return }
                if self.reader.isActive {
                    let d = self.reader.duration
                    guard d > 0 else { return }
                    self.reader.scrub(to: e.positionTime / d)
                    self.reader.commitScrub()
                    return
                }
                guard let p = self.player else { return }
                p.seek(to: CMTime(seconds: e.positionTime, preferredTimescale: 600))
            }
            return .success
        }
    }

    /// Spiral artwork for the system player, rendered once. With artwork +
    /// full metadata the lock screen / Dynamic Island shows a real
    /// now-playing card (title, Alicia, series · episode, art) instead of a
    /// bare speaker glyph.
    private static let nowPlayingArtwork: MPMediaItemArtwork? = {
        guard let image = UIImage(named: "ArtSpiral") else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }()

    private func publishNowPlaying() {
        guard let track = nowPlaying else { return }
        let album = [track.series.isEmpty ? "Made for Hector" : track.series,
                     track.label ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: "Alicia",
            MPMediaItemPropertyAlbumTitle: album,
            MPMediaItemPropertyPlaybackDuration: track.duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artwork = Self.nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress * track.duration
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingElapsed(_ seconds: Double) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = seconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func stopPlayer() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallObserver = nil
        player?.pause()
        player = nil
    }

    func next(chooseTopic: Bool = true) {
        guard let current = nowPlaying,
              let i = tracks.firstIndex(of: current) else { return }
        play(tracks[(i + 1) % tracks.count], chooseTopic: chooseTopic)
    }

    func previous() {
        guard let current = nowPlaying,
              let i = tracks.firstIndex(of: current) else { return }
        play(tracks[(i - 1 + tracks.count) % tracks.count])
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                guard self.isPlaying, let d = self.nowPlaying?.duration, d > 0 else { continue }
                self.progress = min(1, self.progress + 0.5 / d)
                if self.progress >= 1 { self.next(chooseTopic: false) }
            }
        }
    }

    // MARK: Canvas
    /// `image` is the canvas as PNG — when present, Alicia sees what was
    /// actually drawn (vision pass on the backend) before replying.
    func requestComplement(for title: String, image: Data? = nil) {
        Task {
            let art = await service.complement(title, imageData: image)
            gallery.insert(art, at: 0)
        }
    }

    // MARK: Canvas co-creation
    /// Her stroke layers, oldest first — rendered beneath PencilKit so
    /// Hector keeps drawing on top of her, she on top of him.
    var canvasOverlays: [UIImage] = []
    var cocreateCaption: String?
    var isCocreating = false

    /// Send the flattened canvas; she draws from where the pencil stopped.
    func aliciaContinues(composite: UIImage, canvasSize: CGSize,
                         anchor: CGPoint?) async {
        guard let png = composite.pngData(), !isCocreating else { return }
        isCocreating = true
        defer { isCocreating = false }
        guard let result = await service.cocreate(
            image: png, width: Int(canvasSize.width), height: Int(canvasSize.height),
            anchor: anchor)
        else {
            cocreateCaption = "couldn't reach her — try again"
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: result.overlay)
            if let image = UIImage(data: data) {
                canvasOverlays.append(image)
                cocreateCaption = result.caption
            }
        } catch {
            cocreateCaption = "couldn't fetch her strokes — try again"
        }
    }

    func clearCanvasCocreation() {
        canvasOverlays = []
        cocreateCaption = nil
    }
}
