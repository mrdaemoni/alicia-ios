#!/usr/bin/env python3
"""Exercise the production DTO, reading and playlist-add paths with inert IO."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / 'Alicia'
def extract(path, start):
    source = (root / path).read_text()
    begin = source.index(start)
    brace = source.index('{', begin)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[begin:end]

program = '''
import Foundation
import CryptoKit
struct SpeechChunk: Hashable {}
struct SpeechDTO: Decodable {}
''' + '\n'.join([
    extract('Core/SpeechReader.swift', 'struct Readable:'),
    extract('Core/Models.swift', 'struct FeaturedSynthesis:'),
    extract('Core/Models.swift', 'struct Playlist:'),
    extract('Core/LiveAliciaService.swift', 'private struct PlaylistDTO:').replace('private struct', 'struct', 1),
]) + '''
final class Store {
    var sent: [String: String] = [:]
    func playlistAction(_ action: String, _ fields: [String: String]) async {
        precondition(action == "add")
        sent = fields
    }
''' + extract('Core/AppStore.swift', '    func addToPlaylist(_ id: String, synthesis:') + '''
}

let store = Store()
for (suffix, label) in [("", "A quiet day"), (",\\"display_title\\":\\"A quiet day · Nov 25, 2026\\"", "A quiet day · Nov 25, 2026"),
                        (",\\"display_title\\":\\"Morning · A quiet day · Nov 25, 2026\\"", "Morning · A quiet day · Nov 25, 2026")] {
    let json = "{\\"title\\":\\"A quiet day\\",\\"body\\":\\"Body to read\\"" + suffix + "}"
    let dto = try JSONDecoder().decode(PlaylistDTO.ItemDTO.self, from: Data(json.utf8))
    let item = Playlist.Item(id: "2026-11-25", kind: "synthesis", title: dto.title!, body: dto.body!,
                             source: "alicia_morning_briefing", duration: 0, speechChunks: [], displayTitle: dto.display_title)
    precondition(item.visibleTitle == label)
    precondition(item.readable.speechChunks.isEmpty)
    precondition(item.readable.spokenText == "A quiet day.\\n\\nBody to read")
    let opened = FeaturedSynthesis(title: item.title, excerpt: "", body: item.body, date: item.source,
                                  stableReadingID: item.readable.stableID, displayTitle: item.displayTitle)
    precondition(opened.visibleTitle == label)
    precondition(opened.readable.visibleTitle == label)
    precondition(opened.readable.spokenText == item.readable.spokenText)
    precondition(opened.pinID == "synthesis:A quiet day")
    await store.addToPlaylist("manual", synthesis: opened)
    precondition(store.sent["title"] == "A quiet day" && store.sent["id"] == opened.pinID)
}
print("Playlist display title, fallback, audio, pin and add checks passed")
'''
with tempfile.TemporaryDirectory() as directory:
    main = Path(directory) / 'main.swift'
    main.write_text(program)
    subprocess.run(['swift', str(main)], check=True)
