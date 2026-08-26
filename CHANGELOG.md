# Changelog

## 0.1.0

Initial release.

- `:ndef` sessions: read the NDEF message off a tag, decoded in pure Elixir by
  `MobNfc.Ndef`.
- `:tag` sessions: keep the tag connected and exchange raw APDUs with
  `MobNfc.transceive/2` (ISO-DEP on Android, MiFare / ISO 7816 on iOS).
- `MobNfc.available?/0` distinguishes missing hardware from NFC switched off.
- iOS: CoreNFC `NFCTagReaderSession`. Android: `NfcAdapter` reader mode.
