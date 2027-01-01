import Foundation
import Observation
import CryptoKit

struct ReadingSubmission: Codable, Equatable {
    var id = UUID().uuidString.lowercased()
    var title = ""
    var author = ""
    var question = ""
    var text = ""

    static let maximumCharacters = 200_000

    var sourceHash: String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    func matches(_ receipt: ReadingPass) -> Bool {
        id.lowercased() == receipt.id.lowercased() && sourceHash == receipt.source_sha256
            && title == receipt.title && author == receipt.author && question == receipt.question
    }

    var validation: String? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give this reading a title." }
        if title.unicodeScalars.count > 160 { return "Keep the title under 161 characters." }
        if author.unicodeScalars.count > 200 { return "Keep the author line under 201 characters." }
        if question.unicodeScalars.count > 4_000 { return "Keep your question under 4,001 characters." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Paste a text or import a text file." }
        if text.unicodeScalars.count > Self.maximumCharacters { return "This reading is too long. Add a complete section of up to 200,000 characters." }
        if text.contains("\0") { return "This file contains non-text characters. Import a UTF-8 text file." }
        return nil
    }

    static func imported(_ data: Data, filename: String, into draft: Self) throws -> Self {
        guard data.count <= 1_000_000, let text = String(data: data, encoding: .utf8) else {
            throw ReadingDraftError.message("Choose a UTF-8 .txt or .md file, up to 1 MB.")
        }
        var result = draft
        result.text = text
        if result.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.title = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        }
        if let error = result.validation { throw ReadingDraftError.message(error) }
        return result
    }

    static func importedFile(_ url: URL, into draft: Self) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(65_536, 1_000_001 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            if bytes.count > 1_000_000 { throw ReadingDraftError.message("Choose a text file up to 1 MB.") }
        }
        return try imported(bytes, filename: url.lastPathComponent, into: draft)
    }
}

enum ReadingDraftError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

/// Draft and immutable send share one atomic envelope. A failed response keeps
/// both; edits are disabled while an uncertain send is pending.
struct ReadingDraftEnvelope: Codable, Equatable {
    var draft = ReadingSubmission()
    var pending: ReadingSubmission?
}

@MainActor @Observable
final class ReadingDraftStore {
    private(set) var envelope: ReadingDraftEnvelope
    private(set) var error: String?
    private(set) var loadFailed = false
    private let url: URL

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReadingIntake/draft.json")
    }

    init(url: URL? = nil) {
        let url = url ?? Self.defaultURL
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                envelope = try JSONDecoder().decode(ReadingDraftEnvelope.self, from: Data(contentsOf: url))
            } catch {
                envelope = ReadingDraftEnvelope()
                loadFailed = true
                self.error = "Your saved reading draft could not be opened. Its file has been kept."
            }
        } else { envelope = ReadingDraftEnvelope() }
    }

    func update(_ draft: ReadingSubmission) {
        guard envelope.pending == nil, !loadFailed else { return }
        if !persist(ReadingDraftEnvelope(draft: draft)) {
            // A disk error must not make the last typed/pasted text disappear
            // from the open editor, even though it cannot yet be called saved.
            envelope.draft = draft
        }
    }

    func freeze() -> ReadingSubmission? {
        guard !loadFailed else { return nil }
        if let pending = envelope.pending { return pending }
        guard envelope.draft.validation == nil else { return nil }
        let frozen = envelope.draft
        guard persist(ReadingDraftEnvelope(draft: frozen, pending: frozen)) else { return nil }
        return frozen
    }

    func acknowledge(_ receipt: ReadingPass) {
        guard receipt.source_saved, envelope.pending?.matches(receipt) == true else { return }
        // Only a matching server receipt lets the phone release its original.
        persist(ReadingDraftEnvelope())
    }

    func reject() {
        guard !loadFailed else { return }
        var recovered = envelope.pending ?? envelope.draft
        recovered.id = UUID().uuidString.lowercased()
        persist(ReadingDraftEnvelope(draft: recovered))
    }

    func beginFreshDraft() {
        guard loadFailed else { return }
        do {
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("draft-unreadable-" + UUID().uuidString + ".json")
            try FileManager.default.moveItem(at: url, to: backup)
            loadFailed = false
            persist(ReadingDraftEnvelope())
        } catch {
            self.error = "The saved draft could not be kept safely. Keep the original text and try again."
        }
    }

    @discardableResult private func persist(_ value: ReadingDraftEnvelope) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            envelope = value
            self.error = nil
            return true
        } catch {
            self.error = "Your reading draft could not be saved on this phone. Keep the original text and try again."
            return false
        }
    }
}

struct ReadingPass: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var author: String
    var question: String
    var status: String
    var source_path: String
    var source_sha256: String
    var source_saved: Bool
    var created_at: String
    var updated_at: String
    var prepared_at: String
    var answer_title: String
    var answer: String
    var error: String
    var provider: String
    var model: String
    var response_id: String
    var text_chars: Int
    var text: String?

    /// The app omits emoji in displayed prose; keep all source whitespace.
    /// `text` remains the exact capture used by Copy exact original.
    var sourcePreview: String? {
        text.map { original in
            let kept = original.unicodeScalars.filter { scalar in
                !(scalar.properties.isEmojiPresentation ||
                  (scalar.properties.isEmoji && scalar.value >= 0x1F000) ||
                  scalar.value == 0xFE0F || scalar.value == 0x200D)
            }
            return String(String.UnicodeScalarView(kept))
        }
    }

    var statusLine: String {
        switch status {
        case "prepared": return "Her reading is ready"
        case "reading": return "Saved · Alicia is reading"
        case "queued": return "Saved · Waiting for Alicia"
        case "failed": return source_saved ? "Saved · Her reading needs another try" : "Received · Saving needs attention"
        default: return "Received · Saving the original"
        }
    }
    var isWorking: Bool { ["received", "queued", "reading"].contains(status) }
}

struct ReadingShelf: Codable {
    var readings: [ReadingPass]
    var max_text_chars: Int
}

struct ReadingResponse: Codable {
    var reading: ReadingPass?
    var max_text_chars: Int
}

enum ReadingTransport<Value> {
    case value(Value)
    case rejected(String)
    case unavailable
    case cancelled
}

#if DEBUG
/// Process-local, synthetic fixture. No backend, source file or live state.
actor ReadingIntakePreview {
    static let shared = ReadingIntakePreview()
    private var rows: [String: ReadingPass] = [:]
    private var polls: [String: Int] = [:]
    private var failedOnce = false
    func shelf() -> ReadingShelf {
        ReadingShelf(readings: Array(rows.values), max_text_chars: ReadingSubmission.maximumCharacters)
    }
    func read(_ id: String, source: Bool) -> ReadingResponse {
        guard var row = rows[id] else { return ReadingResponse(reading: nil, max_text_chars: 200_000) }
        let count = (polls[id] ?? 0) + 1
        polls[id] = count
        row.status = count >= 2 ? "prepared" : "reading"
        if row.status == "prepared" {
            row.answer_title = "Preview · Leave room for a different reading"
            row.answer = "Preview: I would keep one question open across the day. Morning can name an expectation, afternoon can develop the idea, and evening can test the explanation I offered. Your answer should change what I say next. Saving a text does not tell me you agree with it."
            row.provider = "preview"; row.model = "synthetic"; row.response_id = "preview-receipt"
        }
        rows[id] = row
        if !source { row.text = nil }
        return ReadingResponse(reading: row, max_text_chars: 200_000)
    }
    func submit(_ value: ReadingSubmission) -> ReadingTransport<ReadingResponse> {
        if let old = rows[value.id] {
            guard value.matches(old) else { return .rejected("Preview: this receipt has different text.") }
            return .value(ReadingResponse(reading: old, max_text_chars: 200_000))
        }
        let row = ReadingPass(id: value.id, title: value.title, author: value.author, question: value.question,
            status: "queued", source_path: "Short reads/Preview.md", source_sha256: value.sourceHash,
            source_saved: true, created_at: "2026-12-29T20:00:00Z", updated_at: "2026-12-29T20:00:00Z",
            prepared_at: "", answer_title: "", answer: "", error: "", provider: "", model: "", response_id: "",
            text_chars: value.text.unicodeScalars.count, text: value.text)
        rows[value.id] = row
        if ProcessInfo.processInfo.arguments.contains("--reading-intake-fail-once"), !failedOnce {
            failedOnce = true
            return .unavailable
        }
        return .value(ReadingResponse(reading: row, max_text_chars: 200_000))
    }
}
#endif
