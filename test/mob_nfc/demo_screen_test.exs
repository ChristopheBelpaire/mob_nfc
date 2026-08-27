defmodule MobNfc.DemoScreenTest do
  @moduledoc """
  Drives the demo screen through the same callbacks the on-device runtime does.
  Nothing here touches NFC hardware — the screen only ever sees the messages the
  NIF would send, so the whole path from tag bytes to rendered text is testable
  on the host.
  """
  use Mob.ScreenCase

  alias MobNfc.Ndef

  defp tag_message(records) do
    {:ok, ndef} = Ndef.encode(records)
    {:nfc, :tag, %{id: <<0x04, 0x1A, 0x2B, 0x3C>>, tech: ["NfcA", "Ndef"], ndef: ndef, max_transceive: 253}}
  end

  test "renders a scan button and emits only renderable node types" do
    view = mount_screen(MobNfc.DemoScreen)

    # text/1 only collects :text nodes, so the button's label is read off the
    # node itself rather than out of the flattened text.
    assert find(view, :button, text: "Scan tag")
    assert_renderable(view)
  end

  test "shows which technologies the tag reports" do
    view =
      MobNfc.DemoScreen
      |> mount_screen()
      |> render_info(tag_message([Ndef.uri_record("https://mob.dev")]))

    assert text(view) =~ "NfcA, Ndef"
  end

  test "shows the tag UID in hex" do
    view =
      MobNfc.DemoScreen
      |> mount_screen()
      |> render_info(tag_message([Ndef.uri_record("https://mob.dev")]))

    assert text(view) =~ "UID: 041A2B3C"
  end

  test "renders every record of a multi-record tag" do
    records = [
      Ndef.uri_record("https://selinko.com/p/42"),
      Ndef.text_record("Bouteille 42", "fr"),
      %{tnf: :mime_media, type: "application/json", id: "", payload: ~s({"lot":7})}
    ]

    view = MobNfc.DemoScreen |> mount_screen() |> render_info(tag_message(records))
    rendered = text(view)

    assert rendered =~ "https://selinko.com/p/42"
    assert rendered =~ "Bouteille 42 (fr)"
    assert rendered =~ "application/json, 9 bytes"
    assert rendered =~ "Read 3 record(s)"
    assert_renderable(view)
  end

  test "reports a tag that carries no NDEF message without treating it as an error" do
    message = {:nfc, :tag, %{id: <<1, 2>>, tech: ["NfcA"], ndef: nil, max_transceive: 0}}
    view = MobNfc.DemoScreen |> mount_screen() |> render_info(message)

    assert text(view) =~ "no NDEF message on it"
    assert text(view) =~ "UID: 0102"
  end

  describe "raw command probe" do
    defp probe_view(tech) do
      MobNfc.DemoScreen
      |> mount_screen()
      |> render_info({:tap, :probe})
      |> render_info({:nfc, :tag, %{id: <<1, 2>>, tech: tech, ndef: nil, max_transceive: 253}})
    end

    test "sends Get System Information to an ISO 15693 tag" do
      view = probe_view(["NfcV", "Ndef"])
      assert text(view) =~ "ISO 15693 Get System Information"
      assert text(view) =~ "022B"
    end

    test "sends a SELECT to an ISO-DEP tag" do
      view = probe_view(["IsoDep", "NfcA"])
      assert text(view) =~ "SELECT NDEF application"
      assert text(view) =~ "00A4040007D2760000850101"
    end

    test "sends a Type 2 READ to an NTAG" do
      view = probe_view(["NfcA", "MifareUltralight"])
      assert text(view) =~ "Type 2 READ page 0"
      assert text(view) =~ "3000"
    end

    test "says so when no probe fits the technology" do
      view = probe_view(["NfcF"])
      assert text(view) =~ "No probe command known for NfcF"
    end

    test "shows the response in hex" do
      view =
        ["NfcV"]
        |> probe_view()
        |> render_info({:nfc, :response, <<0x00, 0x0F, 0xAB>>})

      assert text(view) =~ "Response: 3 bytes"
      assert text(view) =~ "000FAB"
    end

    test "scanning after a probe goes back to the NDEF path" do
      # Regression: the mode used to be inferred from the probe output, which
      # a Scan tag never cleared — so every scan after one Raw command
      # transceived into an :ndef session and reported :no_tag.
      view =
        ["NfcV"]
        |> probe_view()
        |> render_info({:tap, :scan})
        |> render_info(tag_message([Ndef.uri_record("https://mob.dev")]))

      assert text(view) =~ "https://mob.dev"
      refute text(view) =~ "Sent:"
    end

    test "a probe does not take the NDEF path" do
      view = probe_view(["NfcV", "Ndef"])
      refute text(view) =~ "no NDEF message"
    end
  end

  test "surfaces a session error" do
    message = {:nfc, :error, %{reason: :timeout, message: "no tag presented"}}
    view = MobNfc.DemoScreen |> mount_screen() |> render_info(message)

    assert text(view) =~ "timeout: no tag presented"
  end

  test "a session that closes with nothing read stops claiming it is waiting" do
    view =
      MobNfc.DemoScreen
      |> mount_screen()
      |> render_info({:tap, :scan})
      |> render_info({:nfc, :session_closed})

    refute text(view) =~ "Waiting for a tag"
    assert text(view) =~ "no tag read"
  end

  test "a closed session leaves the last result on screen" do
    view =
      MobNfc.DemoScreen
      |> mount_screen()
      |> render_info(tag_message([Ndef.uri_record("https://mob.dev")]))
      |> render_info({:nfc, :session_closed})

    assert text(view) =~ "https://mob.dev"
  end
end
