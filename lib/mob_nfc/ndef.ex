defmodule MobNfc.Ndef do
  @moduledoc """
  Pure-Elixir NDEF message decoding.

  The native side hands the raw NDEF message bytes straight through — parsing
  happens here so it is testable on the host with no device, and so a caller
  that only wants the bytes (a signed payload to verify, say) never pays for a
  parse it did not ask for.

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
end
