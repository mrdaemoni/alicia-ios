import Foundation

/// How the last exchange with the backend went — the difference between
/// "she has nothing new" and "she's unreachable / the token died", which
/// used to be invisible (every failure decayed to empty data).
enum ConnectionState {
    case ok
    case unauthorized   // 401/403 — rotated or wrong token
    case reaching       // a request failed and is being retried
    case unreachable    // retries exhausted
}

/// Tiny shared signal set by the live fetch layer and read by the UI
/// (RootView's banner). Mock mode never touches it, so it stays `.ok`.
@MainActor
@Observable
final class ConnectionStatus {
    static let shared = ConnectionStatus()
    var state: ConnectionState = .ok

    /// Callable from any thread (URLSession callbacks) — hops to the main
    /// actor before mutating.
    ///
    /// A success outranks everything: several fetches run at once on a load,
    /// and one slow call finishing after a fast one must not put the banner
    /// back up over a screen that is visibly full of her. `.ok` therefore
    /// always wins, and only a fetch that has exhausted its retries may set
    /// `.unreachable`.
    nonisolated static func note(_ new: ConnectionState) {
        Task { @MainActor in
            if new == .reaching, shared.state == .ok, shared.lastSuccess.timeIntervalSinceNow > -2 {
                return      // a blip inside a working load is not worth saying
            }
            if new == .ok { shared.lastSuccess = .now }
            if shared.state != new { shared.state = new }
        }
    }

    private var lastSuccess = Date.distantPast
}

/// The one backend-owned boundary between local/subscription intelligence and
/// paid model APIs. It is intentionally global: a screen must never imply that
/// only chat is free while voice or a background reader can still spend.
struct IntelligenceModeState: Codable, Equatable {
    var version: Int
    var mode: String
    var changedAt: String
    var source: String
    var primary: String
    var heavyLane: String
    var paidModelAPIs: Bool
    var notice: String

    var isLocalFirst: Bool { mode == "local_first" }

    static let balanced = IntelligenceModeState(
        version: 1, mode: "balanced", changedAt: "", source: "default",
        primary: "hybrid", heavyLane: "cloud_api_allowed",
        paidModelAPIs: true, notice: "Hybrid routing may use paid model APIs."
    )
    static let localPreview = IntelligenceModeState(
        version: 1, mode: "local_first", changedAt: "", source: "preview",
        primary: "qwen_local", heavyLane: "claude_subscription",
        paidModelAPIs: false,
        notice: "Qwen is the default. Jev, Gemini audio enrichment, and Gemini natural voice remain allowed; other paid model APIs are off."
    )

    enum CodingKeys: String, CodingKey {
        case version, mode, source, primary, notice
        case changedAt = "changed_at"
        case heavyLane = "heavy_lane"
        case paidModelAPIs = "paid_model_apis"
    }
}

/// One rendered piece of a reading, in speaking order.
struct SpeechChunk: Hashable {
    var url: URL
    var duration: TimeInterval
    var text: String = ""
    var cues: [NarrationCue] = []
    var timingStatus: String = "unavailable"
    var spokenText: String = ""
    var speechBackend: String = ""
    /// A steerable-briefing piece may start and end inside its file (seconds
    /// in the file). `duration` is always the part that plays.
    var clipStart: TimeInterval = 0
    var clipEnd: TimeInterval? = nil
    /// Which segment variant this piece is, when it is one.
    var piece: BriefingPiece? = nil
}

/// Where a read-aloud request got to.
///
/// Her voice is rendered in chunks, smallest first, so `streaming` arrives
/// within seconds and playback starts on the lead chunk while the rest of a
/// long piece is still being made. `duration` is the whole piece either way —
/// estimated while incomplete — so the scrub bar never grows under the finger.
enum SpeechStatus: Equatable {
    case ready(chunks: [SpeechChunk], duration: TimeInterval)
    case streaming(chunks: [SpeechChunk], duration: TimeInterval)
    case rendering
    case failed          // TTS backends all fell over; try again later
    case unavailable     // no live backend (mock mode / offline)
}

/// The single seam between the UI and Alicia's backend.
/// Swap `MockAliciaService` for a real URLSession-backed implementation and
/// the whole app is "networked" without touching any view.
protocol AliciaService {
    func readingShelf() async -> ReadingTransport<ReadingShelf>
    func reading(id: String, source: Bool) async -> ReadingTransport<ReadingResponse>
    func submitReading(_ submission: ReadingSubmission) async -> ReadingTransport<ReadingResponse>
    func retryReading(id: String) async -> ReadingTransport<ReadingResponse>
    func livePresence() async -> LivePresenceFact?
    func reportPresence(_ event: PresenceEvent) async -> Bool
    func intelligenceMode() async -> IntelligenceModeState?
    func setIntelligenceMode(_ mode: String) async -> IntelligenceModeState?
    func askBody(_ text: String) async -> BodyAnswer?
    func askBody(_ text: String, requestID: String) async -> BodyAnswer?
    func bodySource(id: String, offset: Int, expectedHash: String) async -> BodySourcePage?
    func bodyOverview() async -> BodyOverview?
    func saveBodyEvent(_ event: BodyEvent) async -> BodySaveResult?
    func episodeReading(episodeID: String, prepare: Bool) async -> SpeechStatus
    func morningBriefing() async -> MorningBriefing?
    /// Afternoon and Evening with Alicia for Us (CL-20261126-us-day-episodes). Read-only.
    func dayEpisodes() async -> DayEpisodes?
    func briefingFeedback(_ mutation: BriefingFeedbackMutation) async -> BriefingFeedbackResult?
    /// Steer, receipt or Landed / Didn't land for the steerable briefing.
    func morningBriefingPost(_ endpoint: BriefingEndpoint, body: Data) async -> BriefingPostResult
    /// The steering study's weekly note card (CL-20261023-study-note-card).
    func studyNote() async -> StudyNoteStatus?
    func saveStudyNote(_ body: Data) async -> StudyNoteSave
    func collaboration() async -> CollaborationState?
    func collaborationAction(_ mutation: CollaborationMutation) async -> CollaborationResponse?
    func collaborationSource(connectionID: String, resultID: String, evidenceID: String) async -> ContextSource?

    func finalizeVoice(_ finalization: VoiceFinalization) async -> VoiceTransport<VoiceProcessingResponse>
    func retryVoiceTranscription(_ retry: VoiceTranscriptionRetry) async -> VoiceTransport<VoiceProcessingResponse>
    func voiceSubmissionStatus(_ requestID: String) async -> VoiceTransport<VoiceSubmissionStatus>
    func submitVoice(_ submission: VoiceSubmission) async -> VoiceTransport<VoiceSubmissionStatus>
    func voiceReplyURL(_ path: String) -> URL?
    func voiceAction(_ body: [String: Any]) async -> VoiceEvidenceResult?
    func voiceRecordings(recordingID: String) async -> VoiceEvidencePayload?
    func uploadVoice(recordingID: String, segment: VoiceSegment, file: URL) async -> VoiceEvidenceResult?
    /// Her awareness for the particle field.
    func presence() async -> PresenceAwareness?
    /// The frozen record of one finished goal.
    func goalClosure(id: String) async -> GoalClosureRecord?
    func downloadVoice(recordingID: String, segmentID: String) async -> Data?
    func stream(_ prompt: String, voice: Bool, recordingID: String) -> AsyncStream<ChatEvent>
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?) -> AsyncStream<ChatEvent>
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?, surfaceContext: SurfaceContext?) -> AsyncStream<ChatEvent>
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?, surfaceContext: SurfaceContext?, requestID: String) -> AsyncStream<ChatEvent>
    func contextEnrichment(replyID: String) async -> ContextEnrichment?
    func changeContext(_ change: ContextChange) async -> ContextChangeResult?
    func contextSource(replyID: String, itemID: String) async -> ContextSource?
    func episodeDay(day: String) async -> EpisodeDay?
    func episodeAction(_ body: [String: Any]) async -> EpisodeDayResponse?
    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String) async -> WalkReceipt?
    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String, recordingID: String) async -> WalkReceipt?
    /// `surface` names the section a walk was started from when it was not
    /// started from an episode. Both are never empty at once.
    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String, recordingID: String, surface: String) async -> WalkReceipt?
    func conversationHistory() async -> ConversationHistory?
    func dialogueReview(replyID: String) async -> DialogueReview?
    func dialogueReviewAction(_ mutation: DialogueMutation) async -> DialogueMutationResult?
    /// Streams a reply as events: tokens, an optional voice-note URL, and a
    /// final `.done` carrying the backend message id (for reactions).
    func stream(_ prompt: String, voice: Bool) -> AsyncStream<ChatEvent>
    // The four tab-data fetches return nil when the fetch FAILED (network,
    // auth, decode) so the store can keep last-known data — as opposed to
    // an empty array, which means the backend really has nothing.
    func thoughts() async -> [Thought]?
    func tracks() async -> [Track]?
    func gallery() async -> [Artwork]?
    func health() async -> [HealthMetric]?
    /// Messages Alicia sent proactively (her own initiative) — newest first.
    func proactive(limit: Int) async -> [ProactiveMessage]
    /// React to one of her replies with an emoji. Feeds her learning loops.
    func react(messageID: Int, emoji: String) async
    /// React to a proactive message — attaches to its circulation entry.
    func react(proactiveID: String, emoji: String) async
    /// Ask Alicia to respond to a drawing you made. `imageData` is the
    /// canvas as PNG so she can see what you actually drew.
    func complement(_ title: String, imageData: Data?) async -> Artwork
    /// Shownotes markdown for a podcast episode ("S11E04"). Empty if none.
    func episodeNotes(label: String) async -> String
    /// Current thinking-mode state — ("walk"|"drive"|"idle", word count).
    func modeState() async -> (mode: String, words: Int)
    /// A decoded, authenticated read; failure is distinct from idle mode.
    func probeConnection() async -> Bool
    /// Start/end a thinking mode ("start_walk"/"end_walk"). Returns her
    /// acknowledgment message, or nil on failure.
    func modeAction(_ action: String, topic: String) async -> String?
    /// Home-screen greeting grounded in the live conversation; nil offline
    /// (the view falls back to a time-of-day line).
    func greeting() async -> String?
    /// Reply to one of her proactive messages. Lands as Tier-3 capture +
    /// shared history + memory on the backend; returns her answer.
    func reply(proactiveID: String, text: String) async -> String?
    func reply(proactiveID: String, text: String, recordingID: String, episodeID: String) async -> String?
    func reply(proactiveID: String, text: String, recordingID: String, episodeID: String, surfaceContext: SurfaceContext?) async -> String?
    /// Co-creation: send the current canvas composite and where the pencil
    /// stopped (normalized 0…1, nil if unknown); she draws from that point.
    func cocreate(image: Data, width: Int, height: Int,
                  anchor: CGPoint?) async -> (overlay: URL, caption: String)?
    /// The synthesis of the day (rotates at midnight); nil offline.
    func featured() async -> FeaturedSynthesis?
    /// Quote of the moment (three rotations a day); nil offline.
    func quote() async -> (text: String, author: String)?
    /// The real voice ranking from her archetype loop (7-day attributions
    /// + evidence-weighted effectiveness). Empty offline.
    func archetypes() async -> [ArchetypeStat]
    /// What she knows of Hector — now / recently / long term. Nil offline.
    func knowing() async -> KnowingState?
    /// The freshest syntheses off the shelf, readable in full.
    func syntheses() async -> [FeaturedSynthesis]
    /// The vault's thinker network (curated master map).
    func thinkers() async -> ThinkerNetwork?
    /// Every lived day since her birth, growth moments marked.
    func timeline() async -> [TimelineDay]
    /// The Us tab's loop payload: season arc → episode trail → today's
    /// episode → knowledge cards. Nil offline.
    func homeContext() async -> HomeContext?
    /// Verdict on one home knowledge card ("great"/"relevant"/"skip", with
    /// an optional why note). Feeds her card-ordering loop + daily signal.
    func cardFeedback(cardID: String, kind: String, verdict: String,
                      note: String) async -> Bool
    /// Pin/unpin something to the home screen. A pin is also an interest
    /// signal — she records "he's holding this topic" (v26).
    func pin(action: String, id: String, kind: String, title: String,
             body: String, thinker: String, source: String) async -> Bool
    /// Ask her to read `text` aloud. Returns immediately: `.ready` when the
    /// backend already has the m4a, `.rendering` while it makes one.
    /// The live orbit of what we actually talk about (`/api/context`).
    func sharedContext() async -> SharedContext?
    /// Hector's context graph (CL-20260918-context-graph-behaviours).
    func contextGraph() async -> ContextGraph?
    func contextNode(id: String) async -> (node: ContextNode, related: [ContextNode])?
    func contextGraphAct(_ mutation: ContextGraphMutation) async -> ContextGraphMutationResult?
    func contextElevation() async -> ContextElevation?
    func contextTranslate(title: String) async -> ContextTranslation?
    func contextArrangement() async -> ContextArrangement?

    /// Her morning/evening self-reflections (`/api/reflections`).
    func reflections() async -> [Reflection]?

    func requestSpeech(text: String, kind: String) async -> SpeechStatus
    /// Studio's listening queues. Empty offline.
    func playlists() async -> [Playlist]
    /// One queue mutation — create / rename / delete / add / remove /
    /// reorder. Returns the whole refreshed shelf, so the app never has to
    /// reconcile a local copy against the server's. Nil on failure.
    func playlistAction(_ action: String, body: [String: Any]) async -> [Playlist]?

    /// Fire-and-forget presence telemetry — what he DID, not what he tapped.
    /// See PresenceTracker. Returns nothing: a dropped batch must never be
    /// visible to him.
    func recordEvents(_ events: [[String: Any]]) async

    /// Her weekly mind note — what she is stuck on, what she worked out about
    /// him, and the receipt behind each claim. Empty on a week with nothing
    /// citable, and then the view renders nothing rather than a placeholder:
    /// a quiet week is a fact about the week.
    func mindNote() async -> String
}

extension AliciaService {
    func readingShelf() async -> ReadingTransport<ReadingShelf> {
#if DEBUG
        if self is MockAliciaService, ProcessInfo.processInfo.arguments.contains("--reading-intake-preview") {
            return .value(await ReadingIntakePreview.shared.shelf())
        }
#endif
        return .unavailable
    }
    func reading(id: String, source: Bool) async -> ReadingTransport<ReadingResponse> {
#if DEBUG
        if self is MockAliciaService, ProcessInfo.processInfo.arguments.contains("--reading-intake-preview") {
            return .value(await ReadingIntakePreview.shared.read(id, source: source))
        }
#endif
        return .unavailable
    }
    func submitReading(_ submission: ReadingSubmission) async -> ReadingTransport<ReadingResponse> {
#if DEBUG
        if self is MockAliciaService, ProcessInfo.processInfo.arguments.contains("--reading-intake-preview") {
            return await ReadingIntakePreview.shared.submit(submission)
        }
#endif
        return .unavailable
    }
    func retryReading(id: String) async -> ReadingTransport<ReadingResponse> { await reading(id: id, source: false) }
    func livePresence() async -> LivePresenceFact? { nil }
    func reportPresence(_ event: PresenceEvent) async -> Bool { false }
    func probeConnection() async -> Bool { false }
    func intelligenceMode() async -> IntelligenceModeState? {
#if DEBUG
        if self is MockAliciaService { return .localPreview }
#endif
        return nil
    }
    func setIntelligenceMode(_ mode: String) async -> IntelligenceModeState? {
#if DEBUG
        if self is MockAliciaService { return mode == "local_first" ? .localPreview : .balanced }
#endif
        return nil
    }
    func contextGraph() async -> ContextGraph? { nil }
    func contextNode(id: String) async -> (node: ContextNode, related: [ContextNode])? { nil }
    func contextGraphAct(_ mutation: ContextGraphMutation) async -> ContextGraphMutationResult? { nil }
    func contextElevation() async -> ContextElevation? { nil }
    func contextTranslate(title: String) async -> ContextTranslation? { nil }
    func contextArrangement() async -> ContextArrangement? { nil }
    func morningBriefing() async -> MorningBriefing? {
#if DEBUG
        // Invented fixture (this repo is public): a ready briefing with a playlist.
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-steer-preview") {
            return await BriefingSteeringPreview.briefing()
        }
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-preview") {
            return await MorningBriefingPreview.value
        }
#endif
        return nil
    }
    func dayEpisodes() async -> DayEpisodes? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--day-episodes-preview") { return DayEpisodesPreview.value }
#endif
        return nil
    }
    func briefingFeedback(_ mutation: BriefingFeedbackMutation) async -> BriefingFeedbackResult? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-preview") {
            return await MorningBriefingPreview.save(mutation)
        }
#endif
        return nil
    }
    func morningBriefingPost(_ endpoint: BriefingEndpoint, body: Data) async -> BriefingPostResult {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-steer-preview") {
            return await BriefingSteeringPreview.answer(endpoint, body: body)
        }
#endif
        return .unreachable
    }
    func studyNote() async -> StudyNoteStatus? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--study-note-preview") { return await StudyNotePreview.status() }
#endif
        return nil
    }
    func saveStudyNote(_ body: Data) async -> StudyNoteSave {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--study-note-preview") { return await StudyNotePreview.save(body) }
#endif
        return .unreachable
    }
    func collaboration() async -> CollaborationState? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--collaboration-preview") { return await CollaborationPreview.shared.read() }
#endif
        return nil
    }
    func collaborationAction(_ mutation: CollaborationMutation) async -> CollaborationResponse? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--collaboration-preview") { return await CollaborationPreview.shared.save(mutation) }
#endif
        return nil
    }
    func collaborationSource(connectionID: String, resultID: String, evidenceID: String) async -> ContextSource? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--collaboration-preview") { return ContextSource(title: "Preview source", text: "Preview: removal serves the outcome; it is not an end in itself.", notice: "Fixture source. No live file was read.") }
#endif
        return nil
    }

    func reply(proactiveID: String, text: String, recordingID: String, episodeID: String, surfaceContext: SurfaceContext?) async -> String? {
        await reply(proactiveID: proactiveID, text: text, recordingID: recordingID, episodeID: episodeID)
    }

    func reply(proactiveID: String, text: String, recordingID: String, episodeID: String) async -> String? {
        await reply(proactiveID: proactiveID, text: text)
    }

    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String, recordingID: String) async -> WalkReceipt? {
        await finishWalk(text: text, episodeID: episodeID, requestID: requestID, prompt: prompt)
    }
    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String, recordingID: String, surface: String) async -> WalkReceipt? {
        await finishWalk(text: text, episodeID: episodeID, requestID: requestID, prompt: prompt)
    }
    func finalizeVoice(_ finalization: VoiceFinalization) async -> VoiceTransport<VoiceProcessingResponse> { .unavailable }
    func retryVoiceTranscription(_ retry: VoiceTranscriptionRetry) async -> VoiceTransport<VoiceProcessingResponse> { .unavailable }
    func voiceSubmissionStatus(_ requestID: String) async -> VoiceTransport<VoiceSubmissionStatus> { .unavailable }
    func submitVoice(_ submission: VoiceSubmission) async -> VoiceTransport<VoiceSubmissionStatus> { .unavailable }
    func voiceReplyURL(_ path: String) -> URL? { nil }
    func voiceAction(_ body: [String: Any]) async -> VoiceEvidenceResult? { nil }
    func voiceRecordings(recordingID: String) async -> VoiceEvidencePayload? { nil }
    func uploadVoice(recordingID: String, segment: VoiceSegment, file: URL) async -> VoiceEvidenceResult? { nil }
    func presence() async -> PresenceAwareness? { nil }
    func goalClosure(id: String) async -> GoalClosureRecord? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--finished-goals-preview") { return CollaborationPreview.finishedRecord }
#endif
        return nil
    }
    func downloadVoice(recordingID: String, segmentID: String) async -> Data? { nil }
    func stream(_ prompt: String, voice: Bool, recordingID: String) -> AsyncStream<ChatEvent> {
        stream(prompt, voice: voice)
    }
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?, surfaceContext: SurfaceContext?) -> AsyncStream<ChatEvent> {
        stream(prompt, voice: voice, recordingID: recordingID, workContext: workContext)
    }

    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?) -> AsyncStream<ChatEvent> {
        guard let workContext else { return stream(prompt, voice: voice, recordingID: recordingID) }
        return AsyncStream { continuation in
            #if DEBUG
            if self is MockAliciaService {
                continuation.yield(.token("Preview · We are discussing \(workContext.sectionTitle) for \(workContext.goalTitle). No live message was sent."))
            } else {
                continuation.yield(.token("This service cannot carry the selected passage. Your goal context has been kept; reconnect before sending."))
            }
            #else
            continuation.yield(.token("This service cannot carry the selected passage. Reconnect before sending."))
            #endif
            continuation.yield(.done(messageID: nil)); continuation.finish()
        }
    }

}

struct TimelineDay: Decodable, Hashable, Identifiable {
    var date: String
    var headline: String
    var what: [String]
    var growth: [String]
    var milestone: Bool
    /// What she learned about Hector that day (v22 legibility pass).
    var learned: [String]?
    /// The idea the day circulated (empty when the day had no clear one).
    var thread: String?
    var goal: String?
    /// The day's dominant voice — her emblem marks the spine (v26).
    var archetype: String?
    /// Where he was that day, when the phone reported it. Absent for every day
    /// before 2026-09-18, which is most of the arc — a missing place is
    /// missing, never inferred from a neighbouring day.
    var place: Place?
    var id: String { date }

    struct Place: Decodable, Hashable {
        var locality: String
        var district: String
        var region: String
        var named: String

        /// "Palo Alto · home", "Seattle · Belltown · away".
        var label: String {
            var out = locality
            if !district.isEmpty { out += " · " + district }
            switch named {
            case "home":       out += " · home"
            case "office":     out += " · the office"
            case "travelling": out += " · away"
            default:           break
            }
            return out
        }
    }
}

struct KnowingClaim: Decodable, Hashable {
    var claim: String
    var dimension: String
    var confidence: Double
}

struct KnowingLongterm: Decodable, Hashable {
    var learnings: Int
    var dimensions: [String]
    var memory_rules: Int
    var days: Int
}

struct KnowingState: Decodable, Hashable {
    var now: [KnowingClaim]
    var recent: [KnowingClaim]
    var recent_count: Int
    var longterm: KnowingLongterm
}

struct Thinker: Decodable, Hashable, Identifiable {
    var name: String
    var anchor: Bool
    var tagline: String
    var themes: [String]
    var works: String
    var relation: String
    /// Traversal edges: the thinkers most connected to this one (absent in
    /// older payloads, hence optional).
    var related: [RelatedThinker]? = nil
    /// Corrected Wikipedia slug (v29 portrait audit) — names that hit
    /// disambiguation pages or carry vault typos resolve through this.
    var wiki: String? = nil
    var id: String { name }
}

struct ThinkerNetwork: Decodable {
    var themes: [String]
    var thinkers: [Thinker]
}

/// One voice's live loop state.
struct ArchetypeStat: Decodable, Hashable {
    var name: String
    var count: Int
    var effectiveness: Double
}

/// In-memory stand-in so the app runs with zero backend.
struct MockAliciaService: AliciaService {
    func contextEnrichment(replyID: String) async -> ContextEnrichment? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dialogue-review-preview") || ProcessInfo.processInfo.arguments.contains("--episode-day-preview") {
            return await ContextPreviewStore.shared.read(replyID)
        }
#endif
        return nil
    }
    func changeContext(_ change: ContextChange) async -> ContextChangeResult? {
#if DEBUG
        return await ContextPreviewStore.shared.save(change)
#else
        return nil
#endif
    }
    func contextSource(replyID: String, itemID: String) async -> ContextSource? {
#if DEBUG
        return ContextSource(title: "Preview source", text: "A source excerpt is evidence, not proof of an implemented feature.", notice: "Fixture source, no live file read.")
#else
        return nil
#endif
    }
    func episodeDay(day: String) async -> EpisodeDay? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--episode-continuity-preview") {
            return await EpisodeChoicePreviewStore.shared.current
        }
        if ProcessInfo.processInfo.arguments.contains("--episode-day-preview") { return EpisodeDay.preview }
#endif
        return nil
    }
    func episodeAction(_ body: [String: Any]) async -> EpisodeDayResponse? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--episode-continuity-preview") {
            return await EpisodeChoicePreviewStore.shared.act(body)
        }
#endif
        return nil
    }
    func finishWalk(text: String, episodeID: String, requestID: String, prompt: String) async -> WalkReceipt? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--voice-save-preview") { return WalkReceipt(ok: true) }
#endif
        return nil
    }
    func conversationHistory() async -> ConversationHistory? { nil }
    func dialogueReview(replyID: String) async -> DialogueReview? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--dialogue-review-") }) { return await DialogueReviewPreviewStore.shared.read() }
#endif
        return nil
    }
    func dialogueReviewAction(_ mutation: DialogueMutation) async -> DialogueMutationResult? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--dialogue-review-") }) {
            return await DialogueReviewPreviewStore.shared.save(mutation)
        }
#endif
        return nil
    }
#if DEBUG
    /// `--reply-draft-preview`: received, then her words arriving, then the final reply. Invented text.
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?, surfaceContext: SurfaceContext?, requestID: String) -> AsyncStream<ChatEvent> {
        guard ProcessInfo.processInfo.arguments.contains("--reply-draft-preview") else {
            return stream(prompt, voice: voice, recordingID: recordingID, workContext: workContext, surfaceContext: surfaceContext)
        }
        return AsyncStream { continuation in
            Task {
                continuation.yield(.accepted(requestID))
                try? await Task.sleep(for: .seconds(4))
                for words in ["The second", "The second draft is", "The second draft is closer to what you meant"] {
                    continuation.yield(.draft(words))
                    try? await Task.sleep(for: .seconds(2))
                }
                continuation.yield(.token("The second draft is closer to what you meant."))
                continuation.yield(.done(messageID: nil))
                continuation.finish()
            }
        }
    }
#endif

    func stream(_ prompt: String, voice: Bool) -> AsyncStream<ChatEvent> {
        let reply = SampleData.reply(to: prompt)
        return AsyncStream { continuation in
            Task {
                for word in reply.split(separator: " ", omittingEmptySubsequences: false) {
                    try? await Task.sleep(for: .milliseconds(45))
                    continuation.yield(.token(String(word) + " "))
                }
                continuation.yield(.done(messageID: nil))
                continuation.finish()
            }
        }
    }

    func sharedContext() async -> SharedContext? { SampleData.sharedContext }
    func contextGraph() async -> ContextGraph? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--context-graph-") || $0 == "--episode-day-preview" }) { return SampleData.contextGraph }
#endif
        return nil
    }
    func contextNode(id: String) async -> (node: ContextNode, related: [ContextNode])? {
        guard let node = SampleData.contextGraph.nodes.first(where: { $0.id == id }) else { return nil }
        return (node, SampleData.contextGraph.nodes.filter { node.related.contains($0.id) })
    }
    func contextGraphAct(_ mutation: ContextGraphMutation) async -> ContextGraphMutationResult? {
        guard var node = SampleData.contextGraph.nodes.first(where: { $0.id == mutation.id }) else { return nil }
        switch mutation.action {
        case "confirm": node.status = "confirmed"; node.needs_review = false
        case "correct": node.status = "stated"; node.needs_review = false; node.body = mutation.text
        case "retire": node.status = "retired"
        default: break
        }
        return ContextGraphMutationResult(ok: true, node: node, error: nil, updated: nil)
    }
    func contextArrangement() async -> ContextArrangement? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--context-graph-") || $0 == "--episode-day-preview" }) { return SampleData.contextArrangement }
#endif
        return nil
    }
    func contextElevation() async -> ContextElevation? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--context-graph-") || $0 == "--episode-day-preview" }) { return SampleData.contextElevation }
#endif
        return nil
    }
    func reflections() async -> [Reflection]? { SampleData.reflections }
    func thoughts() async -> [Thought]? { SampleData.thoughts }
    func tracks() async -> [Track]? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--work-review-preview") {
            return [Track(title: "Preview · Sculpture and subtraction", mood: "Consider", duration: 300,
                symbol: "", season: 15, episode: 3, label: "S15E03", collection: "S15", collectionTitle: "Season 15")]
        }
#endif
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--episode-continuity-preview") {
            return [Track(title: "Preview · Endings Chosen", mood: "Fixture", duration: 1300, symbol: "", season: 15, episode: 7, label: "S15E07", collection: "S15", collectionTitle: "Preview episodes"),
                    Track(title: "Preview · The Discard Log", mood: "Fixture", duration: 1200, symbol: "", season: 15, episode: 6, label: "S15E06", collection: "S15", collectionTitle: "Preview episodes")]
        }
#endif
        return SampleData.tracks
    }
    func gallery() async -> [Artwork]? { SampleData.gallery }
    func health() async -> [HealthMetric]? { SampleData.health }
    func proactive(limit: Int) async -> [ProactiveMessage] { [] }
    func react(messageID: Int, emoji: String) async {}
    func recordEvents(_ events: [[String: Any]]) async {}
    func mindNote() async -> String { "" }
    func react(proactiveID: String, emoji: String) async {}

    func complement(_ title: String, imageData: Data?) async -> Artwork {
        try? await Task.sleep(for: .milliseconds(700))
        return Artwork(title: "Reply to \"\(title)\"",
                       note: "Alicia's response to your sketch",
                       symbol: "sparkle",
                       author: .alicia)
    }

    func episodeNotes(label: String) async -> String { "" }
    func modeState() async -> (mode: String, words: Int) { ("idle", 0) }
    func modeAction(_ action: String, topic: String) async -> String? { nil }
    func greeting() async -> String? { nil }
    func reply(proactiveID: String, text: String) async -> String? {
        try? await Task.sleep(for: .milliseconds(600))
        return "I hear you — say more when you're ready."
    }

    func cocreate(image: Data, width: Int, height: Int,
                  anchor: CGPoint?) async -> (overlay: URL, caption: String)? {
        nil   // co-creation needs the live backend
    }

    func quote() async -> (text: String, author: String)? {
        ("The end of a melody is not its goal.", "Friedrich Nietzsche")
    }

    func archetypes() async -> [ArchetypeStat] { [] }
    func knowing() async -> KnowingState? { nil }
    func syntheses() async -> [FeaturedSynthesis] { [] }
    func thinkers() async -> ThinkerNetwork? { nil }
    func timeline() async -> [TimelineDay] { [] }
    func cardFeedback(cardID: String, kind: String, verdict: String,
                      note: String) async -> Bool { true }
    func pin(action: String, id: String, kind: String, title: String,
             body: String, thinker: String, source: String) async -> Bool { true }
    /// Mock mode has no TTS and exposes the same honest unavailable state.
    func requestSpeech(text: String, kind: String) async -> SpeechStatus {
        .unavailable
    }

    /// Playlists live server-side; mock mode shows the empty shelf rather
    /// than inventing queues Hector never made.
    func playlists() async -> [Playlist] {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--morning-briefing-preview") {
            return [Playlist(id: "preview-briefing-playlist", name: "Preview · This morning", items: [
                .init(id: "preview-item", kind: "synthesis", title: "Preview · A note on rhythm",
                      body: "Preview body.", source: "preview", duration: 60, speechChunks: [])],
                duration: 60, ready: 0)]
        }
#endif
        return []
    }
    func playlistAction(_ action: String, body: [String: Any]) async -> [Playlist]? { nil }

    func homeContext() async -> HomeContext? {
        HomeContext(
            season: .init(
                season: 11, series: "Memories of My Future Self",
                title: "Emergence, Not Emergency",
                subtitle: "Eight episodes on the hardest tempo there is: acting without alarm.",
                premise: "How do you act from a hand that has stopped gripping?",
                movements: [], movementNow: "Movement III — THE PRACTICE",
                episodes: (1...8).map { n in
                    .init(episode: n, label: String(format: "S11E%02d", n),
                          title: "Episode \(n)", claim: "",
                          heard: n < 7, isToday: n == 8)
                },
                heardCount: 6, total: 8),
            trail: [
                .init(label: "S11E07", title: "Strict With the Present Self",
                      pickedDate: "", daysAgo: 2, claim: ""),
                .init(label: "S11E06", title: "Trust Is an Architecture",
                      pickedDate: "", daysAgo: 3, claim: ""),
            ],
            today: .init(label: "S11E08",
                         title: "The Doer and the Done Are Not Separate",
                         pickedDate: "", isToday: true,
                         focus: "Actorless action is not passivity — it is the highest precision.",
                         claim: "", about: "", quote: "The best work of my life left no fingerprints."),
            cards: [
                .init(id: "S11E08:quote:0", kind: "quote",
                      title: "From today's episode",
                      body: "The best work of my life left no fingerprints.",
                      thinker: "", tagline: "", themes: [], source: "S11E08", badge: ""),
                .init(id: "S11E08:thinker:zhuangzi", kind: "thinker",
                      title: "Zhuangzi",
                      body: "Cook Ding's blade, effortless because it follows the grain.",
                      thinker: "Zhuangzi", tagline: "the way beyond skill",
                      themes: ["mastery"], source: "S11E08", badge: ""),
            ],
            contextLine: "S11E08 — The Doer and the Done Are Not Separate.")
    }

    func featured() async -> FeaturedSynthesis? {
        FeaturedSynthesis(
            title: "The map is a promise the territory keeps breaking",
            excerpt: "A sample synthesis so the card has a shape in mock mode — the live shelf holds nine hundred of these.",
            body: "A sample synthesis so the card has a shape in mock mode.",
            date: "2026-07-05")
    }
}

extension AliciaService {
    func episodeReading(episodeID: String, prepare: Bool) async -> SpeechStatus { .unavailable }
}

// Older/mock services show an honest unavailable Body surface.
extension AliciaService {
    func askBody(_ text: String) async -> BodyAnswer? { nil }
    func askBody(_ text: String, requestID: String) async -> BodyAnswer? { await askBody(text) }
    func stream(_ prompt: String, voice: Bool, recordingID: String, workContext: WorkDialogueContext?, surfaceContext: SurfaceContext?, requestID: String) -> AsyncStream<ChatEvent> {
        stream(prompt, voice: voice, recordingID: recordingID, workContext: workContext, surfaceContext: surfaceContext)
    }
    func bodySource(id: String, offset: Int, expectedHash: String) async -> BodySourcePage? { nil }
    func bodyOverview() async -> BodyOverview? { nil }
    func saveBodyEvent(_ event: BodyEvent) async -> BodySaveResult? { nil }
}
