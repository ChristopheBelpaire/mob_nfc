defmodule MobNfc.Ndef do
  @moduledoc """
  Pure-Elixir NDEF message encoding and decoding.

  The native side hands the raw NDEF message bytes straight through — parsing
  happens here so it is testable on the host with no device, and so a caller
  that only wants the bytes (a signed payload to verify, say) never pays for a
  parse it did not ask for. `encode/1` is the same trade in reverse: it builds
  the bytes you hand to `MobNfc.transceive/2` when writing a tag.

  Wire format is NFC Forum "NDEF 1.0": a message is a sequence of records, each
  a header byte (MB/ME/CF/SR/IL flags + a 3-bit TNF), a type length, a payload
  length (1 byte when SR is set, 4 big-endian bytes otherwise), an optional id
  length, then the type, id and payload bytes.
  """

  @type tnf ::
          :empty
          | :well_known
          | :mime_media
          | :absolute_uri
          | :external
          | :unknown
          | :unchanged
          | :reserved

  @type t :: %{tnf: tnf(), type: binary(), id: binary(), payload: binary()}

  # NFC Forum URI Record Type Definition, abbreviation table (0x00..0x23).
  @uri_prefixes {
    "",
    "http://www.",
    "https://www.",
    "http://",
    "https://",
    "tel:",
    "mailto:",
    "ftp://anonymous:anonymous@",
    "ftp://ftp.",
    "ftps://",
    "sftp://",
    "smb://",
    "nfs://",
    "ftp://",
    "dav://",
    "news:",
    "telnet://",
    "imap:",
    "rtsp://",
    "urn:",
    "pop:",
    "sip:",
    "sips:",
    "tftp:",
    "btspp://",
    "btl2cap://",
    "btgoep://",
    "tcpobex://",
    "irdaobex://",
    "file://",
    "urn:epc:id:",
    "urn:epc:tag:",
    "urn:epc:pat:",
    "urn:epc:raw:",
    "urn:epc:",
    "urn:nfc:"
  }

  @doc """
  Decode a raw NDEF message into its records.

  Chunked records (the CF flag) are not reassembled — they are rare on the
  tags this plugin targets, and silently concatenating them would hide a
  malformed message. Such a message returns `{:error, :chunked_unsupported}`.

      iex> MobNfc.Ndef.decode(<<0xD1, 1, 8, ?U, 0x04, "mob.dev">>)
      {:ok, [%{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>}]}
  """
  @spec decode(binary()) :: {:ok, [t()]} | {:error, atom()}
  def decode(bytes) when is_binary(bytes), do: decode_records(bytes, [])

  defp decode_records(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp decode_records(<<_mb::1, me::1, cf::1, sr::1, il::1, tnf::3, rest::binary>>, acc) do
    with :ok <- reject_chunked(cf),
         {:ok, type_len, rest} <- take_u8(rest),
         {:ok, payload_len, rest} <- take_payload_len(sr, rest),
         {:ok, id_len, rest} <- take_id_len(il, rest),
         {:ok, type, rest} <- take(rest, type_len),
         {:ok, id, rest} <- take(rest, id_len),
         {:ok, payload, rest} <- take(rest, payload_len) do
      record = %{tnf: tnf_atom(tnf), type: type, id: id, payload: payload}
      # A record with ME set ends the message; trailing bytes after it are TLV
      # padding on some tags, not another record, so stop rather than misparse.
      if me == 1, do: {:ok, Enum.reverse([record | acc])}, else: decode_records(rest, [record | acc])
    end
  end

  defp decode_records(_truncated, _acc), do: {:error, :malformed}

  defp reject_chunked(0), do: :ok
  defp reject_chunked(1), do: {:error, :chunked_unsupported}

  defp take_u8(<<n, rest::binary>>), do: {:ok, n, rest}
  defp take_u8(_), do: {:error, :malformed}

  defp take_payload_len(1, <<n, rest::binary>>), do: {:ok, n, rest}
  defp take_payload_len(0, <<n::32, rest::binary>>), do: {:ok, n, rest}
  defp take_payload_len(_, _), do: {:error, :malformed}

  defp take_id_len(0, rest), do: {:ok, 0, rest}
  defp take_id_len(1, <<n, rest::binary>>), do: {:ok, n, rest}
  defp take_id_len(1, _), do: {:error, :malformed}

  defp take(bin, 0), do: {:ok, "", bin}

  defp take(bin, n) when byte_size(bin) >= n do
    <<taken::binary-size(^n), rest::binary>> = bin
    {:ok, taken, rest}
  end

  defp take(_bin, _n), do: {:error, :malformed}

  defp tnf_atom(0), do: :empty
  defp tnf_atom(1), do: :well_known
  defp tnf_atom(2), do: :mime_media
  defp tnf_atom(3), do: :absolute_uri
  defp tnf_atom(4), do: :external
  defp tnf_atom(5), do: :unknown
  defp tnf_atom(6), do: :unchanged
  defp tnf_atom(7), do: :reserved

  @doc """
  Interpret a decoded record's payload.

  Returns `{:uri, url}` for a well-known "U" record (the abbreviation byte
  expanded), `{:text, text, lang}` for a well-known "T" record,
  `{:mime, type, bytes}` for a MIME record, `{:absolute_uri, url}`, and
  `{:raw, bytes}` for everything else — including a well-known record whose
  payload is too short to be either form.

      iex> MobNfc.Ndef.value(%{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>})
      {:uri, "https://mob.dev"}
  """
  @spec value(t()) ::
          {:uri, binary()}
          | {:text, binary(), binary()}
          | {:mime, binary(), binary()}
          | {:absolute_uri, binary()}
          | {:raw, binary()}
  def value(%{tnf: :well_known, type: "U", payload: <<code, rest::binary>>}) do
    prefix = if code < tuple_size(@uri_prefixes), do: elem(@uri_prefixes, code), else: ""
    {:uri, prefix <> rest}
  end

  def value(%{tnf: :well_known, type: "T", payload: <<_utf16::1, _rfu::1, lang_len::6, rest::binary>>})
      when byte_size(rest) >= lang_len do
    <<lang::binary-size(^lang_len), text::binary>> = rest
    {:text, text, lang}
  end

  def value(%{tnf: :mime_media, type: type, payload: payload}), do: {:mime, type, payload}
  def value(%{tnf: :absolute_uri, payload: payload}), do: {:absolute_uri, payload}
  def value(%{payload: payload}), do: {:raw, payload}

  @doc """
  Encode records into a raw NDEF message.

  Sets the MB/ME flags from the record's position, picks the short or long
  payload-length form per record, and emits an id length only for a record that
  carries one. Missing `:type`, `:id` and `:payload` keys default to `""`, so a
  record map need only carry what it actually has.

  An empty list encodes to the canonical empty record `<<0xD0, 0, 0>>` rather
  than to no bytes at all — that is what a reader expects on a tag that has
  been erased, whereas a zero-length message is not a valid NDEF message.

  Returns `{:error, :type_too_long}` / `{:error, :id_too_long}` above 255 bytes
  (the wire format has one byte for each length) and `{:error, :bad_tnf}` for an
  unrecognised TNF.

      iex> MobNfc.Ndef.encode(%{tnf: :well_known, type: "U", payload: <<0x04, "mob.dev">>})
      {:ok, <<0xD1, 1, 8, ?U, 0x04, "mob.dev">>}
  """
  @spec encode([t()] | t()) :: {:ok, binary()} | {:error, atom()}
  def encode(record) when is_map(record), do: encode([record])

  def encode([]), do: {:ok, <<0xD0, 0, 0>>}

  def encode(records) when is_list(records) do
    last = length(records) - 1

    records
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {record, index}, acc ->
      case encode_record(record, index == 0, index == last) do
        {:ok, bytes} -> {:cont, [bytes | acc]}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      acc -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
    end
  end

  defp encode_record(record, first?, last?) do
    type = Map.get(record, :type, "")
    id = Map.get(record, :id, "")
    payload = Map.get(record, :payload, "")

    with {:ok, tnf} <- tnf_bits(Map.get(record, :tnf, :unknown)),
         :ok <- check_length(type, :type_too_long),
         :ok <- check_length(id, :id_too_long) do
      sr = if byte_size(payload) < 256, do: 1, else: 0
      il = if id == "", do: 0, else: 1

      header = <<flag(first?)::1, flag(last?)::1, 0::1, sr::1, il::1, tnf::3>>
      payload_len = if sr == 1, do: <<byte_size(payload)>>, else: <<byte_size(payload)::32>>
      id_len = if il == 1, do: <<byte_size(id)>>, else: <<>>

      {:ok, header <> <<byte_size(type)>> <> payload_len <> id_len <> type <> id <> payload}
    end
  end

  defp flag(true), do: 1
  defp flag(false), do: 0

  defp check_length(bytes, _reason) when byte_size(bytes) <= 255, do: :ok
  defp check_length(_bytes, reason), do: {:error, reason}

  defp tnf_bits(:empty), do: {:ok, 0}
  defp tnf_bits(:well_known), do: {:ok, 1}
  defp tnf_bits(:mime_media), do: {:ok, 2}
  defp tnf_bits(:absolute_uri), do: {:ok, 3}
  defp tnf_bits(:external), do: {:ok, 4}
  defp tnf_bits(:unknown), do: {:ok, 5}
  defp tnf_bits(:unchanged), do: {:ok, 6}
  defp tnf_bits(:reserved), do: {:ok, 7}
  defp tnf_bits(_other), do: {:error, :bad_tnf}

  @doc """
  Build a well-known URI record, abbreviating the longest prefix the NFC Forum
  table covers.

  The abbreviation is not cosmetic — a Type 2 tag has 144 usable bytes on an
  NTAG213, and "https://www." costs 12 of them or 1.

      iex> MobNfc.Ndef.uri_record("https://mob.dev")
      %{tnf: :well_known, type: "U", id: "", payload: <<0x04, "mob.dev">>}
  """
  @spec uri_record(binary()) :: t()
  def uri_record(uri) when is_binary(uri) do
    {code, rest} = abbreviate(uri)
    %{tnf: :well_known, type: "U", id: "", payload: <<code>> <> rest}
  end

  # Index 0 is the empty prefix, which every URI "matches" — skip it and let the
  # no-match case fall back to it, so the longest real prefix always wins.
  defp abbreviate(uri) do
    1..(tuple_size(@uri_prefixes) - 1)
    |> Enum.filter(&String.starts_with?(uri, elem(@uri_prefixes, &1)))
    |> Enum.max_by(&byte_size(elem(@uri_prefixes, &1)), fn -> nil end)
    |> case do
      nil ->
        {0, uri}

      index ->
        {index,
         binary_part(
           uri,
           byte_size(elem(@uri_prefixes, index)),
           byte_size(uri) - byte_size(elem(@uri_prefixes, index))
         )}
    end
  end

  @doc """
  Build a well-known Text record.

  The language code is an IETF tag ("en", "fr-BE"); the text is written as
  UTF-8, which is the encoding the status byte's high bit leaves clear.

      iex> MobNfc.Ndef.text_record("hello", "en")
      %{tnf: :well_known, type: "T", id: "", payload: <<0x02, "enhello">>}
  """
  @spec text_record(binary(), binary()) :: t()
  def text_record(text, lang \\ "en") when is_binary(text) and is_binary(lang) do
    %{tnf: :well_known, type: "T", id: "", payload: <<0::1, 0::1, byte_size(lang)::6>> <> lang <> text}
  end
end
