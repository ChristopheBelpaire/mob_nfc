# Changelog

## Unreleased

- Poll ISO 14443 only by default, configurable via `start_session(socket,
  polling: [...])`. The reader round-robins across the technologies it polls,
  so the previous ISO 14443 + ISO 15693 pair halved how often an NFC-A tag was
  looked for — and NTAG, MIFARE and DESFire all speak ISO 14443.
- iOS: a failed connect or read now calls `restartPolling` (three times) and
  keeps the scan sheet up, instead of ending the session. A hand shifting a
  millimetre drops the field constantly; making that restart the whole flow was
  most of what "reads badly" meant.
- iOS: query the NDEF status before reading, so a tag with no NDEF structure is
  reported as such immediately rather than spending the retry budget on it.
- Android: raise the reader presence-check delay to 500 ms, so brief field
  drops are not read as the tag being removed.

- `MobNfc.available?/0` no longer raises on a build with no native layer
  linked. The Erlang stub tolerates a failed NIF load so the module stays
  loadable, which meant every call raised `:nif_not_loaded` instead — including
  the one function whose job is to answer "can I scan?". It now reports
  `{:error, :unavailable}`, and the session functions report the same thing
  through `{:nfc, :error, _}` rather than crashing the screen.
- Screen tests for `MobNfc.DemoScreen` driven through `Mob.ScreenCase`.

- Android `:tag` sessions fall back to `NfcA` / `NfcB` / `NfcF` / `NfcV` when a
  tag has no `IsoDep` interface. Requiring ISO-DEP locked out every Type 2 tag
  (NTAG213/215/216) — they speak bare ISO 14443-3 frames, not APDUs. iOS never
  had the problem: CoreNFC routes those tags through `sendMiFareCommand`.
- `MobNfc.Ndef.encode/1`, plus `uri_record/1` and `text_record/2` constructors.
  With these, writing a tag works through `transceive/2` — the channel was
  always bidirectional; what was missing was a way to build the bytes.

## 0.1.0

Initial release.

- `:ndef` sessions: read the NDEF message off a tag, decoded in pure Elixir by
  `MobNfc.Ndef`.
- `:tag` sessions: keep the tag connected and exchange raw APDUs with
  `MobNfc.transceive/2` (ISO-DEP on Android, MiFare / ISO 7816 on iOS).
- `MobNfc.available?/0` distinguishes missing hardware from NFC switched off.
- iOS: CoreNFC `NFCTagReaderSession`. Android: `NfcAdapter` reader mode.
