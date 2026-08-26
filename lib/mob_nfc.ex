defmodule MobNfc do
  @moduledoc """
  NFC tag reading and raw APDU exchange — a Mob plugin.

  Two session modes, both driven from a `Mob.Screen`:

    * `:ndef` — read the NDEF message off a tag and stop. Cheapest path, and
      the only one that works on an NDEF-formatted tag with no ISO-DEP applet.
    * `:tag` — keep the tag connected so `transceive/2` can exchange raw
      frames with it. Needed for anything cryptographic (NTAG 424 DNA
      authentication, DESFire, a JavaCard applet) and for writing, which is
      just another command the tag understands.

  Everything is asynchronous — a NIF must never block a scheduler, and both
  platforms are callback-driven anyway. Results arrive as messages to the
  process that started the session:

      handle_info({:nfc, :tag, %{id: binary, tech: [String.t()], ndef: binary | nil,
                                 max_transceive: non_neg_integer()}}, socket)
      handle_info({:nfc, :response, binary}, socket)   # APDU reply, SW1SW2 included
      handle_info({:nfc, :error, %{reason: atom, message: binary}}, socket)
      handle_info({:nfc, :session_closed}, socket)

  `:session_closed` arrives whenever a session ends, including after a
  successful read. A session that ends without ever starting to poll — iOS
  refuses a polling option whose `Info.plist` key is missing — reports
  `{:nfc, :error, %{reason: :session_invalidated}}` first.

  ## Reading a tag

      def handle_info({:tap, :scan}, socket) do
        {:noreply, MobNfc.start_session(socket, mode: :ndef, message: "Hold your phone near the tag")}
      end

      def handle_info({:nfc, :tag, %{ndef: ndef}}, socket) when is_binary(ndef) do
        {:ok, records} = MobNfc.Ndef.decode(ndef)
        {:noreply, Mob.Socket.assign(socket, values: Enum.map(records, &MobNfc.Ndef.value/1))}
      end

  ## Talking to an applet

      socket = MobNfc.start_session(socket, mode: :tag)

      def handle_info({:nfc, :tag, _info}, socket) do
        # SELECT by AID
        {:noreply, MobNfc.transceive(socket, <<0x00, 0xA4, 0x04, 0x00, 0x07, 0xD2, 0x76, 0x00,
                                               0x00, 0x85, 0x01, 0x01, 0x00>>)}
      end

      def handle_info({:nfc, :response, <<data::binary-size(byte_size(resp) - 2), 0x90, 0x00>> = resp}, socket) do
        ...
      end

  The response binary is the applet's reply with its two status bytes still
  attached — splitting them off is left to the caller, since a partial-read
  status like `61xx` or `91AF` is meaningful and stripping it would lose it.

  ## Platform notes

  iOS needs the Near Field Communication Tag Reading capability on the App ID
  and the matching entitlement in `ios/<app>.entitlements`; `:tag` mode against
  an ISO 7816 applet additionally needs the AIDs you SELECT listed under
  `com.apple.developer.nfc.readersession.iso7816.select-identifiers` in
  `Info.plist` — iOS never hands the session a tag whose AID is absent. Android
  needs no runtime permission, but reader mode is bound to the foreground
  Activity: a session started while backgrounded delivers nothing.

  On iOS the OS draws its own scan sheet for the duration of the session; on
  Android there is no system UI, so the app must show its own prompt.
  """

  @default_message "Hold your phone near the NFC tag"

  # The two technologies that need no extra Info.plist key: ISO 14443 (NTAG,
  # MIFARE, DESFire) and ISO 15693 (vicinity tags — ICODE and friends).
  #
  # Polling both costs detection speed, because the reader round-robins across
  # the technologies it is asked for. Narrowing to one is a real optimisation
  # and `:polling` is there for it — but it is not the default, because a
  # default that cannot see a whole family of tags does not read as "slightly
  # slower", it reads as broken hardware.
  @default_polling [:iso14443, :iso15693]

  @doc """
  Whether NFC can be used right now.

  Returns `:ok`, `{:error, :unavailable}` when the device has no NFC hardware
  (or, on iOS, when the entitlement is missing), or `{:error, :disabled}` when
  the hardware is present but switched off in system settings — a distinction
  worth surfacing, since only the second one the user can fix.
  """
  @spec available?() :: :ok | {:error, :unavailable | :disabled}
  def available? do
    case call_nif(fn -> :mob_nfc_nif.nfc_available() end, :unavailable) do
      :ok -> :ok
      other -> {:error, other}
    end
  end

  @doc """
  Start a reader session. Tag results are delivered to the **calling process**,
  so call this from a `Mob.Screen` callback.

  ## Options

    * `:mode` — `:ndef` (default) reads the NDEF message and closes the
      session; `:tag` keeps the tag connected for `transceive/2`.
    * `:message` — prompt shown in the iOS scan sheet. Ignored on Android,
      which has no system scan UI.
    * `:timeout_ms` — close the session after this long with no tag
      (default `20_000`, `0` to never time out). iOS caps a session at 60 s
      regardless.

    * `:polling` — which NFC technologies to poll, as a list. Defaults to
      `[:iso14443, :iso15693]`: NFC-A/B (NTAG, MIFARE, DESFire) plus vicinity
      tags. Narrow it to a single entry to speed up detection — the reader
      alternates between the technologies it polls, so each one it can skip
      makes the others come round more often. `:iso18092` adds FeliCa.

      **iOS honours this in `:tag` mode only.** An `:ndef` session there runs
      on `NFCNDEFReaderSession`, whose discovery sequence iOS controls — and
      which finds tags a raw ISO 15693 inventory misses, which is why `:ndef`
      uses it. Android honours `:polling` in both modes.

      `:iso18092` additionally requires
      `com.apple.developer.nfc.readersession.felica.systemcodes` in the host's
      `Info.plist` with at least one entry — iOS invalidates the session
      before it starts polling if the key is missing, so the scan sheet never
      appears at all.

  Returns the socket immediately. Only one session is active at a time —
  starting a second replaces the first.
  """
  @spec start_session(Mob.Socket.t(), keyword()) :: Mob.Socket.t()
  def start_session(socket, opts \\ []) do
    json = :json.encode(session_opts(opts))
    cast_nif(socket, fn -> :mob_nfc_nif.nfc_start_session(json) end)
  end

  @doc """
  Build the option map passed to `nfc_start_session/1`. Pure function exposed
  so tests can pin the defaults and serialisation without a device.
  """
  @spec session_opts(keyword()) :: map()
  def session_opts(opts) do
    %{
      "mode" => opts |> Keyword.get(:mode, :ndef) |> to_string(),
      "message" => Keyword.get(opts, :message, @default_message),
      "timeout_ms" => Keyword.get(opts, :timeout_ms, 20_000),
      "polling" => opts |> Keyword.get(:polling, @default_polling) |> Enum.map(&to_string/1)
    }
  end

  @doc """
  Close the active session. Safe to call when none is active.
  """
  @spec stop_session(Mob.Socket.t()) :: Mob.Socket.t()
  def stop_session(socket) do
    cast_nif(socket, fn -> :mob_nfc_nif.nfc_stop_session() end)
  end

  @doc """
  Send a command APDU to the connected tag; the reply arrives as
  `{:nfc, :response, binary}`.

  Requires a `:tag` session with a tag already connected — i.e. call it after
  `{:nfc, :tag, _}` has arrived, not before. Sending with no connected tag
  delivers `{:nfc, :error, %{reason: :no_tag}}`.

  The channel is bidirectional, so this is also how you *write* a tag: a
  `WriteData` on a DESFire or an `0xA2` page write on an NTAG is a command like
  any other. Build the NDEF bytes with `MobNfc.Ndef.encode/1`.

  "APDU" is the common case, not the only one. Android picks the first
  transport the tag exposes, in the order `IsoDep`, `NfcA`, `NfcB`, `NfcF`,
  `NfcV` — a Type 2 tag (NTAG213/215/216) has no ISO-DEP interface and speaks
  bare ISO 14443-3 frames instead, so what you send it is `<<0x30, page>>`, not
  an APDU. iOS routes MiFare-family tags through `sendMiFareCommand`, which
  passes bytes through unparsed, and ISO 7816 tags through `sendCommandAPDU`,
  which requires a well-formed APDU.

  Commands longer than the tag's `max_transceive` (reported in the `{:nfc,
  :tag, _}` message, `0` on iOS where CoreNFC exposes no limit) are rejected by
  the transport rather than split — chain them yourself if the tag supports it.
  """
  @spec transceive(Mob.Socket.t(), binary()) :: Mob.Socket.t()
  def transceive(socket, apdu) when is_binary(apdu) do
    hex = Base.encode16(apdu)
    cast_nif(socket, fn -> :mob_nfc_nif.nfc_transceive(hex) end)
  end

  @doc """
  `transceive/2` plus a blocking wait for the matching reply.

  Convenient for a multi-step applet conversation (an authenticate exchange is
  three round trips that only make sense in order), at the cost of blocking the
  calling process — in a `Mob.Screen` that means the screen renders nothing and
  handles no taps until the tag replies. Fine inside a short exchange against a
  tag already connected; reach for `transceive/2` and `handle_info/2` if the UI
  must stay live.

  Returns `{:error, :timeout}` if no reply arrives in `timeout_ms`, and
  `{:error, reason}` if the session reports an error while waiting. Other
  messages stay in the mailbox untouched.
  """
  @spec transceive_sync(Mob.Socket.t(), binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, atom()}
  def transceive_sync(socket, apdu, timeout_ms \\ 5_000) when is_binary(apdu) do
    transceive(socket, apdu)

    receive do
      {:nfc, :response, reply} -> {:ok, reply}
      {:nfc, :error, %{reason: reason}} -> {:error, reason}
    after
      timeout_ms -> {:error, :timeout}
    end
  end

  # ── Degrading without the native layer ──────────────────────────────────
  #
  # src/mob_nfc_nif.erl deliberately tolerates a failed load so the module
  # stays loadable on a host/dev build where no NIF is linked — which means
  # every NIF call raises :nif_not_loaded there instead. A screen asking
  # whether NFC is available must not crash for that, and a plain
  # `mix test` of a host app must not either, so the one specific error is
  # translated into the same answer a device with no NFC radio gives. Any
  # other ErlangError is a real fault and is re-raised untouched.

  defp call_nif(fun, fallback) do
    fun.()
  rescue
    e in ErlangError ->
      if e.original == :nif_not_loaded, do: fallback, else: reraise(e, __STACKTRACE__)
  end

  # The session NIFs return the socket and report asynchronously, so an absent
  # native layer reports the same way anything else goes wrong does — through
  # {:nfc, :error, _} — rather than by a separate return value the caller would
  # have to handle only on the host.
  defp cast_nif(socket, fun) do
    # The Android NIFs report a failure to reach the JVM by RETURNING an atom
    # rather than by raising — and discarding it made a session that never
    # started look exactly like one waiting for a tag, forever. Anything but
    # :ok is reported on the same channel as every other failure.
    case fun.() do
      :ok ->
        socket

      other ->
        send(
          self(),
          {:nfc, :error, %{reason: other, message: "the native layer refused to start the session"}}
        )

        socket
    end
  rescue
    e in ErlangError ->
      if e.original == :nif_not_loaded do
        send(
          self(),
          {:nfc, :error,
           %{reason: :unavailable, message: "the mob_nfc native layer is not linked into this build"}}
        )

        socket
      else
        reraise(e, __STACKTRACE__)
      end
  end
end
