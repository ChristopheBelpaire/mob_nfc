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

  describe "encode/1" do
    test "encodes a single short record" do
      record = %{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>}
      assert Ndef.encode([record]) == {:ok, @uri_message}
    end

    test "accepts a bare record as well as a list" do
      record = %{tnf: :well_known, type: "U", payload: <<0x04, "mob.dev">>}
      assert Ndef.encode(record) == Ndef.encode([record])
    end

    test "defaults missing type, id and payload to empty" do
      assert {:ok, <<0xD5, 0, 0>>} = Ndef.encode(%{tnf: :unknown})
    end

    test "sets MB on the first record and ME on the last" do
      records = List.duplicate(%{tnf: :well_known, type: "T", payload: <<0>>}, 3)
      # Each record here is 5 bytes: header, type len, payload len, "T", payload.
      {:ok, <<first, _::binary-size(4), middle, _::binary-size(4), last, _::binary>>} =
        Ndef.encode(records)

      assert Bitwise.band(first, 0xC0) == 0x80
      assert Bitwise.band(middle, 0xC0) == 0x00
      assert Bitwise.band(last, 0xC0) == 0x40
    end

    test "switches to the 32-bit payload length above 255 bytes" do
      payload = :binary.copy("x", 300)

      assert {:ok, <<header, 1, 300::32, ?T>> <> ^payload} =
               Ndef.encode(%{tnf: :well_known, type: "T", payload: payload})

      assert Bitwise.band(header, 0x10) == 0, "SR must be clear for a long record"
    end

    test "emits an id length only when the record carries an id" do
      assert {:ok, <<header, 1, 1, 2, ?T, "id", 0>>} =
               Ndef.encode(%{tnf: :well_known, type: "T", id: "id", payload: <<0>>})

      assert Bitwise.band(header, 0x08) == 0x08, "IL must be set when an id is present"
    end

    test "an empty list encodes to the canonical empty record" do
      assert Ndef.encode([]) == {:ok, <<0xD0, 0, 0>>}
      assert {:ok, [%{tnf: :empty, type: "", id: "", payload: ""}]} = Ndef.decode(<<0xD0, 0, 0>>)
    end

    test "rejects a type longer than the one-byte length field" do
      assert Ndef.encode(%{tnf: :external, type: :binary.copy("t", 256)}) == {:error, :type_too_long}
    end

    test "rejects an id longer than the one-byte length field" do
      assert Ndef.encode(%{tnf: :external, type: "t", id: :binary.copy("i", 256)}) ==
               {:error, :id_too_long}
    end

    test "rejects an unrecognised TNF" do
      assert Ndef.encode(%{tnf: :nonsense, type: "T"}) == {:error, :bad_tnf}
    end

    test "reports the first failing record rather than encoding a partial message" do
      good = %{tnf: :well_known, type: "T", payload: <<0>>}
      assert Ndef.encode([good, %{tnf: :bogus}, good]) == {:error, :bad_tnf}
    end
  end

  describe "encode/1 round-trips decode/1" do
    test "for a single record" do
      records = [%{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>}]
      {:ok, bytes} = Ndef.encode(records)
      assert Ndef.decode(bytes) == {:ok, records}
    end

    test "for a mixed multi-record message with ids and a long payload" do
      records = [
        %{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>},
        %{tnf: :mime_media, type: "application/json", id: "meta", payload: "{}"},
        %{tnf: :external, type: "example.com:seal", id: "", payload: :binary.copy(<<7>>, 400)}
      ]

      {:ok, bytes} = Ndef.encode(records)
      assert Ndef.decode(bytes) == {:ok, records}
    end

    test "for records built by the constructors" do
      records = [Ndef.uri_record("https://example.com/p/42"), Ndef.text_record("bonjour", "fr")]
      {:ok, bytes} = Ndef.encode(records)
      assert {:ok, decoded} = Ndef.decode(bytes)

      assert Enum.map(decoded, &Ndef.value/1) == [
               {:uri, "https://example.com/p/42"},
               {:text, "bonjour", "fr"}
             ]
    end
  end

  describe "uri_record/1" do
    test "abbreviates the longest matching prefix" do
      # "https://www." (0x02) must win over "https://" (0x04).
      assert %{payload: <<0x02, "mob.dev">>} = Ndef.uri_record("https://www.mob.dev")
    end

    test "leaves a URI with no known prefix unabbreviated" do
      assert %{payload: <<0x00, "spotify:track:xyz">>} = Ndef.uri_record("spotify:track:xyz")
    end

    test "round-trips through value/1" do
      for uri <- ["https://mob.dev", "http://www.example.org/a", "tel:+3221234567", "urn:nfc:x"] do
        assert Ndef.value(Ndef.uri_record(uri)) == {:uri, uri}
      end
    end
  end

  describe "text_record/2" do
    test "defaults to English" do
      assert Ndef.value(Ndef.text_record("hi")) == {:text, "hi", "en"}
    end

    test "carries a regional language tag" do
      assert Ndef.value(Ndef.text_record("bonjour", "fr-BE")) == {:text, "bonjour", "fr-BE"}
    end
  end
end
