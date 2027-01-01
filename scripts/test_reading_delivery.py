"""Execute the actual AppStore reading methods with a fake service and temp drafts."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'Alicia/Core/AppStore.swift').read_text()
methods = source[source.index('    func refreshReadings() async {'):source.index('    // One global spend boundary')]
program = r'''
import Foundation
@MainActor final class FakeService {
 var sent:[ReadingSubmission]=[]
 var nextRead:ReadingResponse = .init(reading:nil,max_text_chars:200000)
 var nextSubmit:ReadingTransport<ReadingResponse> = .unavailable
 var nextRetry:ReadingResponse = .init(reading:nil,max_text_chars:200000)
 var values:[ReadingPass]=[]
 var readingCancelled=false
 func readingShelf() async -> ReadingTransport<ReadingShelf> { .value(.init(readings:values,max_text_chars:200000)) }
 func reading(id:String,source:Bool) async -> ReadingTransport<ReadingResponse> { readingCancelled ? .cancelled : .value(nextRead) }
 func submitReading(_ value:ReadingSubmission) async -> ReadingTransport<ReadingResponse> { sent.append(value);return nextSubmit }
 func retryReading(id:String) async -> ReadingTransport<ReadingResponse> { .value(nextRetry) }
}
@MainActor final class Store {
 let service=FakeService()
 let readingDrafts:ReadingDraftStore
 var readingShelf:[ReadingPass]=[]
 var selectedReading:ReadingPass?
 var readingSending=false
 var readingError=""
 init(_ file:URL) { readingDrafts=ReadingDraftStore(url:file) }
''' + methods + r'''
}
@main struct Checks {
 @MainActor static func main() async throws {
  let dir=FileManager.default.temporaryDirectory.appendingPathComponent("reading-delivery-"+UUID().uuidString)
  defer { try? FileManager.default.removeItem(at:dir) }
  let file=dir.appendingPathComponent("draft.json")
  let store=Store(file)
  var input=ReadingSubmission(); input.title="A full reading";input.author="A supplied author";input.question="What should we question?";input.text="Original text, with its real ending."
  store.readingDrafts.update(input)
  await store.sendReadingDraft()
  precondition(store.service.sent==[input] && store.readingDrafts.envelope.pending==input)
  let restored=Store(file)
  precondition(restored.readingDrafts.envelope.pending==input)
  var row=ReadingPass(id:input.id,title:input.title,author:input.author,question:input.question,status:"queued",source_path:"Short reads/source.md",source_sha256:input.sourceHash,source_saved:true,created_at:"2026-12-29T20:00:00Z",updated_at:"2026-12-29T20:00:00Z",prepared_at:"",answer_title:"",answer:"",error:"",provider:"",model:"",response_id:"",text_chars:input.text.count)
  restored.service.values=[row];restored.service.nextRead = .init(reading:row,max_text_chars:200000)
  await restored.refreshReadings()
  precondition(restored.service.sent.isEmpty && restored.readingDrafts.envelope.pending==nil)
  precondition(restored.readingDrafts.envelope.draft.text.isEmpty && restored.selectedReading?.id==input.id)
  var second=input;second.id=UUID().uuidString.lowercased();second.text="A different original."
  restored.readingDrafts.update(second)
  restored.service.nextSubmit = .value(.init(reading:row,max_text_chars:200000))
  await restored.sendReadingDraft()
  precondition(restored.readingDrafts.envelope.pending==second && !restored.readingError.isEmpty)
  restored.service.nextSubmit = .unavailable
  await restored.sendReadingDraft()
  precondition(restored.service.sent.count==2 && restored.service.sent[0].id==restored.service.sent[1].id)
  restored.service.nextSubmit = .rejected("Check this input.")
  await restored.sendReadingDraft()
  precondition(restored.readingDrafts.envelope.pending==nil && restored.readingDrafts.envelope.draft.text==second.text)
  row.text=input.text
  restored.service.nextRead = .init(reading:row,max_text_chars:200000)
  await restored.refreshReading(row.id,source:true)
  row.text=nil;row.status="prepared";row.answer="The complete answer.";row.updated_at="2026-12-29T20:01:00Z"
  restored.service.nextRead = .init(reading:row,max_text_chars:200000)
  await restored.refreshReading(row.id)
  precondition(restored.selectedReading?.text==input.text && restored.selectedReading?.answer==row.answer)
  row.status="queued";row.updated_at="2026-12-29T20:00:00Z"
  restored.service.nextRead = .init(reading:row,max_text_chars:200000)
  await restored.refreshReading(row.id)
  precondition(restored.selectedReading?.status=="prepared")
  restored.service.nextRetry = .init(reading:row,max_text_chars:200000)
  await restored.retryReading(UUID().uuidString)
  precondition(!restored.readingError.isEmpty && restored.selectedReading?.status=="prepared")
  restored.readingError=""
  restored.service.readingCancelled=true
  await restored.refreshReading(row.id)
  precondition(restored.readingError.isEmpty && restored.selectedReading?.status=="prepared")
  restored.service.nextSubmit = .cancelled
  await restored.sendReadingDraft()
  precondition(restored.readingError.isEmpty && restored.readingDrafts.envelope.pending != nil)
  print("Reading delivery: lost-response recovery, exact acknowledgements, immutable retry, cache and stale-response checks passed")
 }
}
'''
with tempfile.TemporaryDirectory(prefix='reading-delivery-check-') as directory:
    work = Path(directory)
    script = work / 'checks.swift'
    script.write_text(program)
    binary = work / 'checks'
    subprocess.run(['/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc',
        '-sdk', '/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk',
        '-target', 'arm64-apple-macosx15.0', '-parse-as-library', str(root / 'Alicia/Core/ReadingIntake.swift'),
        str(script), '-o', str(binary)], check=True, timeout=120)
    subprocess.run([str(binary)], check=True, timeout=30)
