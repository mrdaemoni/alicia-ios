# Add a reading

Open the conversation sheet from any section except private Body and choose
**Add a reading**. Paste the full text or import a UTF-8 `.md`/`.txt` file,
give it a title, optionally add its author, and write what Alicia should think
about. **Save and read** keeps the original in Short reads and requests her pass.
Your readings lists accepted items, their actual state, the complete prepared
answer and the captured original text.

Source text is separate from a chat message and from your own question. Saving
an author's argument does not make it your belief. Her full response is a
proposal you can consider; it is not an adopted daily instruction or proof of
practice. There is no additional notification cadence.

The original draft is written atomically to a protected local file. A send
freezes its payload and UUID until the server confirms the Short reads save.
Network/auth failures preserve that receipt; a retry cannot create a duplicate
note. A matching acknowledgement clears only that original. File import is
UTF-8-only, bounded to 1 MB and 200,000 Unicode characters, with no silent
truncation or autocorrection of the source. Closing or backgrounding preserves
the draft; the Mac continues an already accepted reading independently.
Transient write errors keep accepting edits in memory and retry local saving.
An unreadable saved draft can be moved aside intact before starting a fresh one.
Cancelled polls leave the last confirmed state alone. The source preview keeps
whitespace but omits emoji with an explicit notice; Copy exact original retains
every captured character, including emoji.

Views use AppStore and AliciaService. The authenticated backend contract is
documented in `alicia/docs/READING_INTAKE.md`: GET/POST `/api/readings` supports
idempotent submission, explicit retry, saved status, full response and original.
Received, saved, reading, prepared and failed remain distinct. The backend
separates a reading source from private-health intent; Body retains its own
private input and offers no reading intake entry point.

The branch requires backend deployment before TestFlight. A simulator SDK
build is not phone installation or physical acceptance; record each in the
shared task `CX-20261229-reading-intake`.
