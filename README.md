# mob_nfc

NFC tag reading and raw APDU exchange for apps built with
[Mob](https://hexdocs.pm/mob).

iOS: CoreNFC `NFCTagReaderSession`. Android: `NfcAdapter` reader mode
(`Ndef` + `IsoDep`).

## Platform support

| Feature | iOS | Android |
|---|---|---|
| `start_session/2` `mode: :ndef` | ✅ | ✅ |
| `start_session/2` `mode: :tag` + `transceive/2` | ✅ MiFare, ISO 7816, ISO 15693 (iOS 14+) | ✅ ISO-DEP, NfcA/B/F/V |
| Writing a tag (via `transceive/2`) | ✅ | ✅ |
| `MobNfc.Ndef` encode + decode | ✅ pure Elixir | ✅ pure Elixir |
| Tag UID in `{:nfc, :tag, _}` | ✅ | ✅ |
| `max_transceive` | ⚠️ always `0` — CoreNFC exposes no limit | ✅ |
| `available?/0` distinguishes `:disabled` | ⚠️ never — iOS has no NFC switch | ✅ |
| High-level `write_ndef/2` helper | ❌ | ❌ |
| HCE card emulation | ❌ | ❌ |

## Installation

```elixir
# mix.exs
{:mob_nfc, "~> 0.1"}

# mob.exs
config :mob, :plugins, [:mob_nfc]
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

`transceive/2` is bidirectional, so writing is a command like any other — build
the bytes with `MobNfc.Ndef.encode/1` and send whatever your tag understands.

```elixir
{:ok, message} = MobNfc.Ndef.encode([MobNfc.Ndef.uri_record("https://selinko.com/p/42")])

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

### Detection speed

`start_session/2` polls `[:iso14443, :iso15693]` by default — the two
technologies that need no extra `Info.plist` key. The reader alternates
between the technologies it is asked to poll, so narrowing the list is a real
speed-up: `polling: [:iso14443]` if all your tags are NTAG/MIFARE/DESFire,
`polling: [:iso15693]` if they are all vicinity tags.

**For ISO 15693 this is not a micro-optimisation.** Vicinity tags couple far
more weakly to an iPhone than ISO 14443 ones, and sharing the duty cycle with
a second technology can be the difference between a tag that reads on contact
and one that takes a dozen attempts. If your tags are ISO 15693, poll it
alone. The bundled demo screen has a selector so you can compare the three
settings against your own tags.

`:iso18092` (FeliCa) also needs
`com.apple.developer.nfc.readersession.felica.systemcodes` in the host's
`Info.plist`, with at least one entry. Without it iOS invalidates the session
before it starts polling and the scan sheet never appears — asking for FeliCa
speculatively breaks every scan.

## Limits

- **No high-level write helper.** Writing works through `transceive/2` (see
  above), but you drive the tag's command set yourself — there is no
  `write_ndef/2` that formats a virgin tag or writes its Capability Container.
- **No host card emulation.** HCE needs a `<service>` fragment in the host
  `AndroidManifest.xml` that a plugin manifest cannot contribute, and it has no
  iOS counterpart at all.
- **Chunked NDEF records are not reassembled.** `MobNfc.Ndef.decode/1` returns
  `{:error, :chunked_unsupported}` rather than silently concatenating them.
- **Android reader mode is bound to the foreground Activity.** A session
  started while the app is backgrounded delivers nothing, and backgrounding
  mid-session stops delivery until the app returns.
- **iOS caps a session at 60 s** regardless of `:timeout_ms`, and shows its own
  scan sheet for the duration. Android shows no system UI — the app must
  prompt.

## License

MIT
