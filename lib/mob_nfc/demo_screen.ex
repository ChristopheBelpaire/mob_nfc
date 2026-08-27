defmodule MobNfc.DemoScreen do
  @moduledoc """
  A ready-to-run sample screen exercising `MobNfc`, shipped so a generated app
  can kick the tires the moment the plugin is activated. Declared in the plugin
  manifest's `:screens`, so the host's home can surface it by route without
  writing any code. Delete it (and the manifest entry) in a real app.
  """
  use Mob.Screen

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     Mob.Socket.assign(socket,
       status: status_for_availability(),
       records: [],
       tag_id: nil,
       tech: [],
       failed?: false,
       probe: nil,
       mode: :ndef
     )}
  end

  defp status_for_availability do
    case MobNfc.available?() do
      :ok -> "Tap to scan an NFC tag"
      {:error, :disabled} -> "NFC is switched off in system settings"
      {:error, :unavailable} -> "This device cannot read NFC tags"
    end
  end

  @impl true
  def render(assigns) do
    tap_scan = {self(), :scan}
    tap_probe = {self(), :probe}

    ~MOB"""
    <Scroll background={:background}>
      <Column background={:background} padding={:space_lg}>
        <Text text="NFC" text_size={:lg} text_color={:on_surface} padding={:space_sm} />
        <Text text={assigns.status} text_size={:sm} text_color={:primary} padding={4} />
        <Spacer size={8} />
        <Text text={tag_text(assigns)} text_size={:sm} text_color={:muted} padding={4} />
        <Spacer size={8} />
        {record_rows(assigns.records)}
        <Spacer size={16} />
        <Button text="Scan tag" background={:primary} text_color={:on_primary} padding={:space_md} fill_width={true} on_tap={tap_scan} />
        <Spacer size={12} />
        <Button text="Raw command" background={:surface} text_color={:on_surface} padding={:space_md} fill_width={true} on_tap={tap_probe} />
        <Spacer size={8} />
        <Text text={probe_text(assigns.probe)} text_size={:sm} text_color={:muted} padding={4} />
      </Column>
    </Scroll>
    """
  end

  # Narrowed from whatever the last Scan tag saw, because on a :tag session the
  # reader alternates between the technologies it polls — and an ISO 15693 tag
  # with marginal coupling does not survive losing half its cycles. On an
  # iPhone this is the difference between an EM4425 being found and never
  # being found at all, not a marginal speed-up.
  defp probe_polling(tech) do
    cond do
      "NfcV" in tech or "ISO15693" in tech -> [:iso15693]
      tech == [] -> [:iso14443, :iso15693]
      true -> [:iso14443]
    end
  end

  defp probe_text(nil),
    do: "Raw command: scan first, then this polls only that tag's technology"

  defp probe_text(text), do: text

  # transceive/2 speaks whatever the tag speaks — there is no universal command,
  # so the probe is picked from the technology list that arrives with the tag.
  # Each of these is a read-only identify/read, safe to fire at an unknown tag.
  defp probe_command(tech) do
    cond do
      "NfcV" in tech or "ISO15693" in tech ->
        # ISO 15693 Get System Information: flags (high data rate), command 0x2B.
        {"ISO 15693 Get System Information", <<0x02, 0x2B>>}

      "IsoDep" in tech or "ISO7816" in tech ->
        # SELECT the NDEF Tag Application by AID (ISO 7816-4).
        {"ISO 7816 SELECT NDEF application",
         <<0x00, 0xA4, 0x04, 0x00, 0x07, 0xD2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01, 0x00>>}

      "MifareUltralight" in tech or "NfcA" in tech or "MiFare" in tech ->
        # Type 2 READ: returns pages 0..3, i.e. 16 bytes, from page 0.
        {"Type 2 READ page 0", <<0x30, 0x00>>}

      true ->
        :unsupported
    end
  end

  defp tag_text(%{tag_id: nil}), do: "No tag read yet"

  # The tech list is the single most useful thing on screen when a tag will not
  # read: it says what the tag actually IS, which is often not what the label on
  # the bag says. A tag reporting "MiFare, ISO14443" will never be found by a
  # session polling ISO 15693, however long you hold it there.
  defp tag_text(%{tag_id: id, tech: tech}) do
    "UID: #{Base.encode16(id)}  ·  #{Enum.join(tech, ", ")}"
  end

  defp record_rows(records) do
    for {value, index} <- Enum.with_index(records) do
      ~MOB"""
      <Text text={"#{index + 1}. #{describe(value)}"} text_size={:sm} text_color={:on_surface} padding={4} />
      """
    end
  end

  defp describe({:uri, url}), do: url
  defp describe({:text, text, lang}), do: "#{text} (#{lang})"
  defp describe({:mime, type, bytes}), do: "#{type}, #{byte_size(bytes)} bytes"
  defp describe({:absolute_uri, url}), do: url
  defp describe({:raw, bytes}), do: Base.encode16(bytes)

  @impl true
  def handle_info({:tap, :scan}, socket) do
    {:noreply,
     socket
     |> MobNfc.start_session(mode: :ndef, message: "Hold your phone near the tag")
     |> Mob.Socket.assign(
       status: "Waiting for a tag…",
       records: [],
       tag_id: nil,
       tech: [],
       failed?: false,
       probe: nil,
       mode: :ndef
     )}
  end

  def handle_info({:tap, :probe}, socket) do
    {:noreply,
     socket
     |> MobNfc.start_session(
       mode: :tag,
       message: "Hold your phone near the tag",
       polling: probe_polling(socket.assigns.tech)
     )
     |> Mob.Socket.assign(
       status: "Waiting for a tag…",
       records: [],
       tag_id: nil,
       tech: [],
       failed?: false,
       probe: "Waiting for a tag to send a command to…",
       mode: :tag
     )}
  end

  # A :tag session was opened by the Raw command button; the tag is connected
  # and waiting, so send it something. An :ndef session gets the NDEF path.
  #
  # This branches on :mode, set alongside each start_session call — NOT on a
  # display field like :probe. Deducing the mode from leftover output meant one
  # Raw command left every later Scan tag transceiving into an :ndef session,
  # which has no connected tag, forever after.
  def handle_info({:nfc, :tag, %{id: id, tech: tech}}, socket) when socket.assigns.mode == :tag do
    socket = Mob.Socket.assign(socket, tag_id: id, tech: tech)

    case probe_command(tech) do
      {label, command} ->
        {:noreply,
         socket
         |> MobNfc.transceive(command)
         |> Mob.Socket.assign(
           status: "Sent: #{label}",
           probe: "→ #{Base.encode16(command)}"
         )}

      :unsupported ->
        {:noreply,
         Mob.Socket.assign(socket,
           status: "No probe command known for #{Enum.join(tech, ", ")}",
           probe: nil
         )}
    end
  end

  def handle_info({:nfc, :tag, %{id: id, tech: tech, ndef: ndef}}, socket) do
    {status, records} = decode_ndef(ndef)
    {:noreply, Mob.Socket.assign(socket, tag_id: id, tech: tech, status: status, records: records)}
  end

  def handle_info({:nfc, :response, bytes}, socket) do
    {:noreply,
     socket
     |> MobNfc.stop_session()
     |> Mob.Socket.assign(
       status: "Response: #{byte_size(bytes)} bytes",
       probe: "← #{Base.encode16(bytes)}"
     )}
  end

  def handle_info({:nfc, :error, %{reason: reason, message: message}}, socket) do
    {:noreply, Mob.Socket.assign(socket, status: "#{reason}: #{message}", failed?: true)}
  end

  # A session can close with nothing read — the user dismissed the sheet, or it
  # timed out. Leaving "Waiting for a tag…" on screen would claim a scan is
  # still running when none is.
  # An error always arrives BEFORE the session_closed that follows it, so
  # overwriting the status here buried the only message that said what actually
  # went wrong — "timeout: no tag presented" became "Session closed", one frame
  # later. Only a session that closed with nothing to say gets this text.
  def handle_info({:nfc, :session_closed}, socket) do
    if socket.assigns.tag_id || socket.assigns.failed? do
      {:noreply, socket}
    else
      {:noreply, Mob.Socket.assign(socket, status: "Session closed — no tag read")}
    end
  end

  defp decode_ndef(nil), do: {"Tag read — no NDEF message on it", []}

  defp decode_ndef(bytes) do
    case MobNfc.Ndef.decode(bytes) do
      {:ok, records} -> {"Read #{length(records)} record(s)", Enum.map(records, &MobNfc.Ndef.value/1)}
      {:error, reason} -> {"NDEF decode failed: #{reason}", []}
    end
  end
end
