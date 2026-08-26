defmodule MobNfc.NdefTest do
  use ExUnit.Case, async: true

  alias MobNfc.Ndef

  # A single short URI record: MB|ME|SR|TNF=1, type len 1, payload len 8,
  # type "U", payload = abbreviation 0x04 ("https://") + "mob.dev".
  @uri_message <<0xD1, 0x01, 0x08, ?U, 0x04, "mob.dev">>

  describe "decode/1" do
    test "reads a single short record" do
      assert {:ok, [record]} = Ndef.decode(@uri_message)
      assert record == %{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>}
    end

    test "reads a two-record message" do
      first = <<0x91, 0x01, 0x08, ?U, 0x04, "mob.dev">>
      last = <<0x51, 0x01, 0x07, ?T, 0x02, "enhello">>
      assert {:ok, [uri, text]} = Ndef.decode(first <> last)
      assert uri.type == "U"
      assert text.type == "T"
    end

    test "reads an id field when the IL flag is set" do
      # MB|ME|SR|IL|TNF=1, type len 1, payload len 1, id len 2
      bytes = <<0xD9, 0x01, 0x01, 0x02, ?T, "id", 0x00>>
      assert {:ok, [%{id: "id", payload: <<0x00>>}]} = Ndef.decode(bytes)
    end

    test "reads a long record with a 32-bit payload length" do
      payload = :binary.copy("x", 300)
      bytes = <<0xC1, 0x01, 300::32, ?T>> <> payload
      assert {:ok, [%{payload: ^payload}]} = Ndef.decode(bytes)
    end

    test "stops at the record carrying the ME flag" do
      # Trailing 0xFE is the NDEF TLV terminator some tags append.
      assert {:ok, [_only]} = Ndef.decode(@uri_message <> <<0xFE>>)
    end

    test "an empty message decodes to no records" do
      assert Ndef.decode("") == {:ok, []}
    end

    test "rejects a chunked record rather than concatenating it" do
      assert Ndef.decode(<<0xB1, 0x01, 0x01, ?T, 0x00>>) == {:error, :chunked_unsupported}
    end

    test "rejects a record whose payload is shorter than its declared length" do
      assert Ndef.decode(<<0xD1, 0x01, 0x08, ?U, 0x04>>) == {:error, :malformed}
    end

    test "rejects a truncated header" do
      assert Ndef.decode(<<0xD1, 0x01>>) == {:error, :malformed}
    end
  end

  describe "value/1" do
    test "expands a URI abbreviation" do
      {:ok, [record]} = Ndef.decode(@uri_message)
      assert Ndef.value(record) == {:uri, "https://mob.dev"}
    end

    test "leaves an unknown abbreviation byte as a bare URI" do
      record = %{tnf: :well_known, type: "U", id: "", payload: <<0xFF, "mob.dev">>}
      assert Ndef.value(record) == {:uri, "mob.dev"}
    end

    test "splits a text record's language code from its text" do
      record = %{tnf: :well_known, type: "T", id: "", payload: <<0x02, "enhello">>}
      assert Ndef.value(record) == {:text, "hello", "en"}
    end

    test "returns a MIME record with its type" do
      record = %{tnf: :mime_media, type: "application/json", id: "", payload: "{}"}
      assert Ndef.value(record) == {:mime, "application/json", "{}"}
    end

    test "falls back to raw bytes for a well-known record it cannot interpret" do
      record = %{tnf: :well_known, type: "Sp", id: "", payload: <<1, 2, 3>>}
      assert Ndef.value(record) == {:raw, <<1, 2, 3>>}
    end

    test "falls back to raw bytes for an empty URI payload" do
      record = %{tnf: :well_known, type: "U", id: "", payload: ""}
      assert Ndef.value(record) == {:raw, ""}
    end
  end
end
