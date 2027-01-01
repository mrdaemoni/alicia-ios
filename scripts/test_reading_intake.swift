import Foundation

@main struct ReadingChecks {
    @MainActor static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reading-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("draft.json")
        var reading = ReadingSubmission()
        reading.title = "An exact source"
        reading.author = "A supplied author"
        reading.question = "What would you question here?"
        reading.text = "\nFirst paragraph.\r\n\nLast paragraph.\n"
        precondition(reading.validation == nil)
        let store = ReadingDraftStore(url: file)
        store.update(reading)
        let frozen = store.freeze()!
        precondition(frozen == reading && store.envelope.pending == reading)
        let recovered = ReadingDraftStore(url: file)
        precondition(recovered.envelope.pending == reading)
        precondition(recovered.freeze() == frozen)
        var changed = reading
        changed.text = "Unconfirmed replacement"
        recovered.update(changed)
        precondition(recovered.envelope.draft == reading)
        var receipt = ReadingPass(id: UUID().uuidString, title: reading.title, author: reading.author,
            question: reading.question, status: "queued", source_path: "Short reads/source.md",
            source_sha256: reading.sourceHash, source_saved: true, created_at: "", updated_at: "",
            prepared_at: "", answer_title: "", answer: "", error: "", provider: "", model: "", response_id: "", text_chars: reading.text.count)
        recovered.acknowledge(receipt)
        precondition(recovered.envelope.pending == reading)
        receipt.id = reading.id
        receipt.source_sha256 = "a wrong source"
        recovered.acknowledge(receipt)
        precondition(recovered.envelope.pending == reading)
        receipt.source_sha256 = reading.sourceHash
        recovered.acknowledge(receipt)
        precondition(recovered.envelope.pending == nil && recovered.envelope.draft.text.isEmpty)
        precondition(ReadingDraftStore(url: file).envelope == recovered.envelope)

        let rejected = ReadingDraftStore(url: folder.appendingPathComponent("reject.json"))
        rejected.update(reading)
        _ = rejected.freeze()
        rejected.reject()
        precondition(rejected.envelope.pending == nil && rejected.envelope.draft.text == reading.text)
        precondition(rejected.envelope.draft.id != reading.id)

        let imported = try ReadingSubmission.imported(Data(reading.text.utf8), filename: "An article.md", into: ReadingSubmission())
        precondition(imported.text.utf8.elementsEqual(reading.text.utf8) && imported.title == "An article")
        let source = folder.appendingPathComponent("original.md")
        try Data(reading.text.utf8).write(to: source)
        let fromFile = try ReadingSubmission.importedFile(source, into: ReadingSubmission())
        precondition(fromFile.text == reading.text)
        do {
            _ = try ReadingSubmission.imported(Data([0xff, 0xfe, 0x80]), filename: "bad.txt", into: reading)
            preconditionFailure("Non-UTF-8 source was accepted")
        } catch { }
        var long = reading
        long.text = String(repeating: "x", count: 200_001)
        precondition(long.validation != nil)
        long.text = String(repeating: "é", count: 60_000) + "\nThe real ending."
        precondition(long.validation == nil)
        let full = try ReadingSubmission.imported(Data(long.text.utf8), filename: "long.md", into: reading)
        precondition(full.text == long.text && full.title == reading.title)
        let malformed = folder.appendingPathComponent("corrupt.json")
        let originalBytes = Data("not JSON, keep me".utf8)
        try originalBytes.write(to: malformed)
        let damaged = ReadingDraftStore(url: malformed)
        precondition(damaged.error != nil)
        damaged.update(reading)
        let keptBytes = try Data(contentsOf: malformed)
        precondition(keptBytes == originalBytes)
        precondition(damaged.freeze() == nil)
        precondition(damaged.loadFailed)
        damaged.beginFreshDraft()
        precondition(!damaged.loadFailed && damaged.error == nil)
        let backups = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("draft-unreadable-") }
        precondition(backups.count == 1)
        let backupBytes = try Data(contentsOf: backups[0])
        precondition(backupBytes == originalBytes)
        damaged.update(reading)
        precondition(damaged.freeze() == reading)

        let blocked = folder.appendingPathComponent("blocked-parent")
        try Data("a file, not a folder".utf8).write(to: blocked)
        let retryable = ReadingDraftStore(url: blocked.appendingPathComponent("draft.json"))
        retryable.update(reading)
        precondition(retryable.error != nil && !retryable.loadFailed)
        var later = reading
        later.text += "\nTyping after a disk failure must survive."
        retryable.update(later)
        precondition(retryable.envelope.draft == later)
        try FileManager.default.removeItem(at: blocked)
        retryable.update(later)
        precondition(retryable.error == nil && retryable.freeze() == later)
        precondition(ReadingDraftStore(url: blocked.appendingPathComponent("draft.json")).envelope.pending == later)

        let payload = """
        {"reading":{"id":"00000000-0000-4000-8000-000000000001","title":"A reading","author":"An author","question":"What changes?","status":"queued","source_path":"Short reads/A reading.md","source_sha256":"hash","source_saved":true,"created_at":"2026-12-29T20:00:00Z","updated_at":"2026-12-29T20:00:00Z","prepared_at":"","answer_title":"","answer":"","error":"","provider":"","model":"","response_id":"","text_chars":61000},"max_text_chars":200000}
        """
        let response = try JSONDecoder().decode(ReadingResponse.self, from: Data(payload.utf8))
        var row = response.reading!
        precondition(row.isWorking && row.source_saved && row.text == nil)
        precondition(row.statusLine.contains("Waiting"))
        row.status = "prepared"
        row.answer = "The complete considered proposal."
        precondition(!row.isWorking && row.statusLine == "Her reading is ready")
        row.status = "failed"; row.source_saved = false
        precondition(row.statusLine == "Received · Saving needs attention")
        row.text = "  Two  spaces.\r\n\nAn ending. 🧪  "
        precondition(row.sourcePreview == "  Two  spaces.\r\n\nAn ending.   ")
        precondition(row.text == "  Two  spaces.\r\n\nAn ending. 🧪  ")
        print("Reading intake: exact import, durable draft, immutable retry, rejection recovery and status checks passed")
    }
}
