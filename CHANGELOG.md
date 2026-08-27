# Changelog

## 0.1.0

Initial release. Verified on an iPhone 14 Pro (iOS 26) and a Galaxy A51
(Android 13).

### Reading

- `:ndef` sessions read the NDEF message off a tag. iOS uses
  `NFCNDEFReaderSession`, Android `NfcAdapter` reader mode with `Ndef`.
- `MobNfc.Ndef` encodes and decodes NDEF messages in pure Elixir, with
  `uri_record/1` and `text_record/2` constructors and a `value/1` interpreter.
- `{:nfc, :tag, _}` carries the tag UID, its technology list and the raw NDEF
  bytes. Technology names use Android's spelling on both platforms, including
  the MIFARE family (`MifareUltralight`, `MiFarePlus`, `IsoDep` +
  `MiFareDESFire`), which iOS otherwise collapses into one name.

### Raw exchange

- `:tag` sessions keep the tag connected for `transceive/2`. Verified against
  Type 2 (`30 00`), ISO 15693 (`02 2B`) and a DESFire-family applet.
- iOS routes MiFare-family tags through `sendMiFareCommand:`, ISO 15693 through
  `sendRequestWithFlag:commandCode:data:` and ISO 7816 through
  `sendCommandAPDU:`. Android picks the first available transport among
  `IsoDep`, `NfcA`, `NfcB`, `NfcF`, `NfcV`.
- One frame convention across platforms: for ISO 15693 the caller sends flags,
  command code and data as one binary, exactly as Android's `NfcV.transceive`
  takes it, and gets the response flag back as the leading byte.

### Sessions

- `:polling` selects which technologies to look for. Narrowing it is what makes
  a weakly-coupling ISO 15693 tag findable at all — see the README.
- `available?/0` separates missing hardware from NFC switched off.
- Failures report through `{:nfc, :error, %{reason:, message:}}`, including a
  session iOS refuses to start and a native layer that is not linked.

### Not in this release

- Writing to a tag is possible through `transceive/2` but has never been
  confirmed against real hardware.
- No `write_ndef/2` helper, and no host card emulation.
