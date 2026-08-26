%% mob_nfc_nif — Erlang NIF module for the NFC tier-1 plugin.
%%
%% iOS: priv/native/ios/mob_nfc_nif.m (Objective-C over CoreNFC —
%% NFCNDEFReaderSession for :ndef mode, NFCTagReaderSession for :tag mode plus
%% sendCommandAPDU). Android: priv/native/jni/mob_nfc_nif.zig bridging to
%% NfcAdapter.enableReaderMode via the io.mob.nfc.MobNfcBridge Kotlin bridge.
%% Both register this module via ERL_NIF_INIT and are statically linked into
%% the host binary on device. On a host dev build neither is linked, so on_load
%% tolerates the failure and the NIFs fall back to nif_error until the native
%% merge links one.
%%
%% APDUs cross the boundary base16-encoded: the Kotlin bridge is reached through
%% JNI NewStringUTF (a jstring, not a byte[]), and hex keeps one representation
%% for both platforms rather than a byte[] path on Android and an NSData path on
%% iOS. Encoding/decoding lives in the MobNfc Elixir wrapper.
-module(mob_nfc_nif).
-export([
    nfc_available/0,
    nfc_start_session/1,
    nfc_stop_session/0,
    nfc_transceive/1
]).
-on_load(init/0).

init() ->
    case erlang:load_nif("mob_nfc_nif", 0) of
        ok -> ok;
        {error, _} -> ok
    end.

nfc_available() ->
    erlang:nif_error(nif_not_loaded).

nfc_start_session(_Json) ->
    erlang:nif_error(nif_not_loaded).

nfc_stop_session() ->
    erlang:nif_error(nif_not_loaded).

nfc_transceive(_HexApdu) ->
    erlang:nif_error(nif_not_loaded).
