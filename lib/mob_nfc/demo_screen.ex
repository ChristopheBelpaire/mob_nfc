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
       polling: :both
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
        <Text text="Poll" text_size={:sm} text_color={:muted} padding={4} />
        <Spacer size={8} />
        <Row fill_width={true}>
          {polling_tab("ISO 14443", :iso14443, assigns.polling)}
          <Spacer size={8} />
          {polling_tab("ISO 15693", :iso15693, assigns.polling)}
          <Spacer size={8} />
          {polling_tab("Both", :both, assigns.polling)}
        </Row>
        <Spacer size={8} />
        <Text text={polling_hint(assigns.polling)} text_size={:sm} text_color={:muted} padding={4} />
        <Spacer size={16} />
        <Button text="Scan tag" background={:primary} text_color={:on_primary} padding={:space_md} fill_width={true} on_tap={tap_scan} />
      </Column>
    </Scroll>
    """
  end

  defp polling_tab(label, key, active) do
    {bg, fg} = if key == active, do: {:primary, :on_primary}, else: {:surface, :on_surface}
    tap = {self(), :"poll_#{key}"}

    ~MOB(<Button text={label} background={bg} text_color={fg} text_size={:sm} padding={:space_sm} weight={1} on_tap={tap} />)
  end

  # Said out loud because a control that silently does nothing is worse than no
  # control: this screen only runs :ndef sessions, and on iOS those are
  # NFCNDEFReaderSession, whose discovery iOS schedules itself.
  defp polling_hint(:both), do: "Android: alternates between both · iOS: ignored in NDEF mode"

  defp polling_hint(_one), do: "Android: this one only, fastest · iOS: ignored in NDEF mode"

  # The reader round-robins across the technologies it polls. ISO 15693 couples
  # more weakly than ISO 14443 to begin with, so sharing the duty cycle can be
  # the difference between a tag that reads instantly and one that barely reads
  # at all — hence a selector here rather than a fixed list.
  defp polling_for(:both), do: [:iso14443, :iso15693]
  defp polling_for(one), do: [one]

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
     |> MobNfc.start_session(
       mode: :ndef,
       message: "Hold your phone near the tag",
       polling: polling_for(socket.assigns.polling)
     )
     |> Mob.Socket.assign(status: "Waiting for a tag…", records: [], tag_id: nil, tech: [])}
  end

  def handle_info({:tap, :poll_iso14443}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :polling, :iso14443)}

  def handle_info({:tap, :poll_iso15693}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :polling, :iso15693)}

  def handle_info({:tap, :poll_both}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :polling, :both)}

  def handle_info({:nfc, :tag, %{id: id, tech: tech, ndef: ndef}}, socket) do
    {status, records} = decode_ndef(ndef)
    {:noreply, Mob.Socket.assign(socket, tag_id: id, tech: tech, status: status, records: records)}
  end

  def handle_info({:nfc, :error, %{reason: reason, message: message}}, socket) do
    {:noreply, Mob.Socket.assign(socket, status: "#{reason}: #{message}")}
  end

  # A session can close with nothing read — the user dismissed the sheet, or it
  # timed out. Leaving "Waiting for a tag…" on screen would claim a scan is
  # still running when none is.
  def handle_info({:nfc, :session_closed}, socket) do
    if socket.assigns.tag_id do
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
