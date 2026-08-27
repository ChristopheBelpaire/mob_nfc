# mob_nfc

NFC tag reading and raw APDU exchange for apps built with
[Mob](https://hexdocs.pm/mob).

iOS: CoreNFC `NFCTagReaderSession`. Android: `NfcAdapter` reader mode
(`Ndef` + `IsoDep`).

## Platform support

Everything below was exercised on hardware — an iPhone 14 Pro (iOS 26) and a
Galaxy A51 (Android 13) — except where the table says otherwise.

| Feature | iOS | Android |
|---|---|---|
| `start_session/2` `mode: :ndef` | ✅ `NFCNDEFReaderSession` | ✅ reader mode + `Ndef` |
| `start_session/2` `mode: :tag` + `transceive/2` | ✅ MiFare, ISO 15693 | ✅ ISO-DEP, NfcA/B/F/V |
| `transceive/2` to an ISO 7816 applet | ⚠️ needs AIDs in `Info.plist` (below) | ✅ |
| Tag UID in `{:nfc, :tag, _}` | ✅ | ✅ |
| `MobNfc.Ndef` encode + decode | ✅ pure Elixir | ✅ pure Elixir |
| Writing a tag (via `transceive/2`) | ⏳ never run against a tag | ⏳ never run against a tag |
| `max_transceive` | ⚠️ always `0` — CoreNFC exposes no limit | ✅ |
| `available?/0` distinguishes `:disabled` | ⚠️ never — iOS has no NFC switch | ✅ |
| `:polling` honoured | `:tag` mode only | both modes |
| High-level `write_ndef/2` helper | ❌ | ❌ |
| HCE card emulation | ❌ | ❌ |

Tag technology names are reported with Android's spelling on **both**
platforms, so one technology check works everywhere. iOS files Ultralight,
Plus and DESFire under a single `NFCTagTypeMiFare`; this plugin reads
`mifareFamily` and reports `MifareUltralight`, `MiFarePlus`, or `IsoDep` +
`MiFareDESFire` accordingly. Without that, a DESFire looks like an Ultralight
and answers a Type 2 READ with `6700`, "wrong length".

## Installation

```elixir
# mix.exs
{:mob_nfc, "~> 0.1"}

# mob.exs
config :mob, :plugins, [:mob_nfc]
```

This plugin is not one of mob's pre-trusted first-party packages, so the build
refuses it until the host records its signature once:

```
mix mob.plugin.trust mob_nfc
```

The plugin manifest merges `NFCReaderUsageDescription` (iOS) and
`android.permission.NFC` (Android) into the host app at build time. There is no
runtime permission to request on either platform: `NFC` is an install-time
permission on Android, and iOS shows its own scan sheet.

**iOS also needs two things the plugin manifest cannot contribute** — the build
prints both as reminders on every `mix mob.deploy --native`:

1. The *Near Field Communication Tag Reading* capability on the App ID, and in
   `ios/<app>.entitlements`:

   ```xml
   <key>com.apple.developer.nfc.readersession.formats</key>
   <array><string>NDEF</string><string>TAG</string></array>
   ```

2. For `transceive/2` against an ISO 7816 applet, the AIDs you SELECT, in
   `Info.plist`:

   ```xml
   <key>com.apple.developer.nfc.readersession.iso7816.select-identifiers</key>
   <array><string>D2760000850101</string></array>
   ```

   iOS never hands the session a tag whose AID is not listed.

## Usage

### Reading an NDEF tag

```elixir
socket = MobNfc.start_session(socket, mode: :ndef, message: "Hold your phone near the tag")

def handle_info({:nfc, :tag, %{id: uid, ndef: ndef}}, socket) when is_binary(ndef) do
  {:ok, records} = MobNfc.Ndef.decode(ndef)
  values = Enum.map(records, &MobNfc.Ndef.value/1)   # [{:uri, "https://…"}, …]
  ...
end
```

`ndef` is `nil` when the tag carries no NDEF message — the `id` and `tech`
fields are still there.

### Talking to an applet

```elixir
socket = MobNfc.start_session(socket, mode: :tag)

def handle_info({:nfc, :tag, _info}, socket) do
  select = <<0x00, 0xA4, 0x04, 0x00, 0x07, 0xD2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01, 0x00>>
  {:noreply, MobNfc.transceive(socket, select)}
end

def handle_info({:nfc, :response, reply}, socket) do
  # reply keeps its trailing SW1SW2 — 61xx and 91AF are meaningful, so they
  # are never stripped for you.
  ...
end
```

For a multi-step exchange (an authenticate is three round trips that only make
sense in order) `MobNfc.transceive_sync/3` blocks the calling process until the
reply arrives, at the cost of a screen that renders nothing while it waits.

### Writing a tag

> **Unproven.** `Ndef.encode/1` is unit-tested and `transceive/2` is verified
> in both directions on both platforms, but no write has ever been confirmed
> against a real tag. The example below is the shape of the thing, not a
> tested recipe.

`transceive/2` is bidirectional, so writing is a command like any other — build
the bytes with `MobNfc.Ndef.encode/1` and send whatever your tag understands.

```elixir
{:ok, message} = MobNfc.Ndef.encode([MobNfc.Ndef.uri_record("https://example.com/p/42")])

# Type 2 tag (NTAG213/215/216): the message goes in a 0x03 TLV terminated by
# 0xFE, written 4 bytes at a time from page 4 with the 0xA2 WRITE command.
tlv = <<0x03, byte_size(message)>> <> message <> <<0xFE>>
padded = tlv <> :binary.copy(<<0>>, rem(-byte_size(tlv), 4))

for {chunk, i} <- padded |> :binary.bin_to_list() |> Enum.chunk_every(4) |> Enum.with_index() do
  MobNfc.transceive(socket, <<0xA2, 4 + i>> <> :binary.list_to_bin(chunk))
end
```

On a DESFire / NTAG 424 DNA the equivalent is a `WriteData` APDU inside an
authenticated session — same call, different bytes.

There is deliberately no `write_ndef/2` wrapper yet: the platform helpers
(`Ndef.writeNdefMessage`, `NFCNDEFTag.writeNDEF`) also handle formatting a
virgin tag and its Capability Container, which is a separate piece of work
from what is here.

### Messages

```elixir
{:nfc, :tag, %{id: binary, tech: [String.t()], ndef: binary | nil, max_transceive: integer}}
{:nfc, :response, binary}
{:nfc, :error, %{reason: atom, message: binary}}
{:nfc, :session_closed}
```

`reason` is one of `:unavailable`, `:disabled`, `:timeout`, `:no_tag`,
`:tag_lost`, `:unsupported_tag`, `:session_invalidated`, `:badarg`.

### Detection speed, and ISO 15693

*Vicinity* is the standards' own word. ISO/IEC 14443 covers "proximity cards"
— NTAG, MIFARE, contactless payment — designed for a couple of centimetres and
a strong, concentrated field. ISO/IEC 15693 covers "vicinity cards" (NFC Forum
Type 5) — ICODE, EM4425 — designed to be read up to about a metre away by a
large gate antenna producing a weak, spread-out field.

A phone is the opposite regime: a small antenna and a concentrated field. So a
vicinity tag, despite its longer nominal range, couples *worse* to a phone than
a proximity tag does. That is the root of everything in this section.

`start_session/2` polls `[:iso14443, :iso15693]` by default — the two
technologies that need no extra `Info.plist` key.

**For ISO 15693 this is not a tuning knob, it decides whether the tag is found
at all.** The reader alternates between the technologies it is asked to poll,
so each extra one halves how often the others come round. A vicinity tag
couples far more weakly than an ISO 14443 one, and on an iPhone an EM4425
(em|echo-V) went from *never discovered* to *discovered reliably* purely by
dropping ISO 14443 from a `:tag` session:

```elixir
MobNfc.start_session(socket, mode: :tag, polling: [:iso15693])
```

Narrow it whenever you know what your tags are. The default stays broad
because a library cannot know, and a default that silently cannot see a whole
family of tags reads as broken hardware rather than as a slower default.

Note the platform asymmetry: on iOS `:polling` applies to `:tag` sessions
only, because an `:ndef` session runs on `NFCNDEFReaderSession`, whose
discovery iOS schedules itself. Android honours it in both modes.

`:iso18092` (FeliCa) also needs
`com.apple.developer.nfc.readersession.felica.systemcodes` in the host's
`Info.plist`, with at least one entry. Without it iOS invalidates the session
before it starts polling and the scan sheet never appears — asking for FeliCa
speculatively breaks every scan.

### Reading a tag that carries no NDEF

A tag whose technology list contains `NdefFormatable` but not `Ndef` has no
NDEF message on it: `ndef` comes back `nil`, and no amount of retrying will
change that. Its contents, if any, are in raw memory blocks — reach them with
`mode: :tag` and `transceive/2`.

## Limits

- **Writing has never been run against a real tag.** `MobNfc.Ndef.encode/1` is
  unit-tested and `transceive/2` is verified in both directions on both
  platforms, so the pieces are there — but no write has been confirmed on
  hardware. Treat it as unproven.
- **No high-level write helper.** There is no `write_ndef/2` that formats a
  virgin tag or writes its Capability Container; you drive the tag's own
  command set.
- **No host card emulation.** HCE needs a `<service>` fragment in the host
  `AndroidManifest.xml` that a plugin manifest cannot contribute, and has no
  iOS counterpart at all.
- **Chunked NDEF records are not reassembled.** `MobNfc.Ndef.decode/1` returns
  `{:error, :chunked_unsupported}` rather than silently concatenating them.
- **Android reader mode is bound to the foreground Activity.** A session
  started while the app is backgrounded delivers nothing.
- **Android keeps the reader enabled for 2.5 s after a session closes.**
  Reader mode is what suppresses Android's own tag dispatch; releasing it while
  the tag is still present hands it to the platform, which opens a browser on
  any URI record.
- **iOS caps a session at 60 s** regardless of `:timeout_ms`, and draws its own
  scan sheet. Android shows no system UI — the app must prompt.
- **NFC hardware differs sharply between phones.** A Galaxy S9 failed to
  communicate with ISO 15693 tags at the controller level (`NfcService: TAG
  ERROR, PROTOCOL: 64`) that a Galaxy A51 reads without trouble. When a tag
  will not read on one device, try another before suspecting the code.

## License

MIT
