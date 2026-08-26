# Changelog

## Unreleased

- iOS reads NDEF through `NFCNDEFReaderSession`. Using `NFCTagReaderSession`
  for both modes — so every `{:nfc, :tag, _}` carried a UID — meant an EM4425
  (em|echo-V, NFC Forum Type 5) that NFC Tools reads on the same phone was
  never discovered at all. iOS schedules its own discovery for an NDEF session
  and reaches tags a raw ISO 15693 inventory does not. The UID is recovered by
  protocol conformance where available. `:tag` mode is unchanged.
- On iOS, `:polling` therefore applies to `:tag` mode only. Android honours it
  in both.

- The demo screen picks which technology to poll (ISO 14443 / ISO 15693 /
  both), so the trade-off can be measured against real tags rather than
  guessed at. Polling a weakly-coupling ISO 15693 tag alongside ISO 14443
  halves how often it is looked for, which on an iPhone is often the
  difference between reading on contact and barely reading.

- Poll `[:iso14443, :iso15693]` by default. Narrowing to ISO 14443 for speed
  made ISO 15693 vicinity tags invisible, which does not read as "slower" —
  it reads as broken hardware. `:polling` is still there to narrow it
  deliberately.
- iOS: `transceive/2` now works on ISO 15693 tags (iOS 14+), via
  `sendRequestWithFlag:commandCode:data:`. The caller passes the same whole
  frame Android's `NfcV.transceive` takes — flags byte, command byte, data —
  and gets back the response flag as the leading byte, also as on Android.

- `start_session/2` takes a `:polling` option choosing which technologies the
  reader looks for.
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
