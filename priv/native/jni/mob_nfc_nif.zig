//! mob_nfc_nif — Android NFC tier-1 plugin NIF (zig).
//!
//! Mirrors mob_camera's zig NIF shape: cache the plugin bridge class + static
//! method ids in a nativeRegister thunk, call them fire-and-forget from the
//! NIFs with the caller's pid, and let the Kotlin side call back through the
//! exported deliver thunks. The Kotlin bridge is io.mob.nfc.MobNfcBridge
//! (NfcAdapter reader mode, Ndef + IsoDep).
//!
//! Build path: compiled via `addZigObject` from `-Dplugin_zig_nifs`, reaching
//! mob-core ERTS / JNI bindings through `@import("erts")` / `@import("jni")`.
//! `get_jenv` + `g_jvm` are mob-core exports linked into the same `.so`.
const std = @import("std");
const erts = @import("erts");
const jni = @import("jni");

// mob-core exports (linked into the same .so). NOT duplicated.
extern fn get_jenv(attached: *c_int) ?*jni.JNIEnv;
extern var g_jvm: ?*jni.JavaVM;

// ── Plugin-owned bridge-class method-id cache ────────────────────────────
const NfcMethods = struct {
    available: jni.JMethodID = null,
    start_session: jni.JMethodID = null,
    stop_session: jni.JMethodID = null,
    transceive: jni.JMethodID = null,
};

var g_nfc: NfcMethods = .{};
var g_nfc_cls: jni.JClass = null;

export fn Java_io_mob_nfc_MobNfcBridge_nativeRegister(jenv: *jni.JNIEnv, cls: jni.JClass) callconv(.c) void {
    g_nfc_cls = jni.newGlobalRef(jenv, cls);
    if (g_nfc_cls == null) return;
    g_nfc.available = jni.getStaticMethodID(jenv, cls, "nfc_available", "()Ljava/lang/String;");
    g_nfc.start_session = jni.getStaticMethodID(jenv, cls, "nfc_start_session", "(JLjava/lang/String;)V");
    g_nfc.stop_session = jni.getStaticMethodID(jenv, cls, "nfc_stop_session", "()V");
    g_nfc.transceive = jni.getStaticMethodID(jenv, cls, "nfc_transceive", "(JLjava/lang/String;)V");
}

// ── Thread-attach + pid round-trip helpers (mirror mob_camera) ────────────
inline fn detachIfAttached(attached: c_int) void {
    if (attached != 0) {
        if (g_jvm) |jvm| jni.detachCurrentThread(jvm);
    }
}

inline fn pidToJlong(pid: erts.ErlNifPid) jni.JLong {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return @bitCast(pid.pid);
    }
    return @intCast(pid.pid);
}

inline fn pidFromLong(jpid: jni.JLong) erts.ErlNifPid {
    if (@sizeOf(erts.ERL_NIF_TERM) == @sizeOf(jni.JLong)) {
        return .{ .pid = @bitCast(jpid) };
    }
    const low: u32 = @truncate(@as(u64, @bitCast(jpid)));
    return .{ .pid = low };
}

/// Call `MobNfcBridge.<method>(pid_long, arg)` — async; results land later via
/// the deliver thunks. Returns :ok unconditionally.
fn callBridgePidStr(env: ?*erts.ErlNifEnv, method: jni.JMethodID, pid: erts.ErlNifPid, arg: [*:0]const u8) erts.ERL_NIF_TERM {
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "unavailable");
    const jarg: jni.JString = jni.newStringUTF(jenv, arg);
    jenv.*.CallStaticVoidMethod.?(jenv, g_nfc_cls, method, pidToJlong(pid), jarg);
    jni.deleteLocalRef(jenv, jarg);
    detachIfAttached(attached);
    return erts.ok(env);
}

// ── Inbound delivery — the Kotlin bridge calls these ─────────────────────
// JNI binds natives by name only, so each export MUST match its Kotlin
// `external fun` declaration slot-for-slot: object references (jbyteArray,
// jstring) rather than pointer+length pairs.

// {:nfc, :tag, %{id: binary, tech: [binary], ndef: binary | nil, max_transceive: int}}
export fn Java_io_mob_nfc_MobNfcBridge_nativeDeliverTag(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    id: jni.JByteArray,
    tech: jni.JString,
    ndef: jni.JByteArray,
    max_transceive: jni.JInt,
) callconv(.c) void {
    _ = cls;
    if (id == null or tech == null or ndef == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const tech_c = jenv.*.GetStringUTFChars.?(jenv, tech, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, tech, tech_c);

    const id_term = byteArrayToBinary(jenv, env, id) orelse return;
    // An empty ndef array is the bridge's "tag carries no NDEF message" signal.
    const ndef_len = jni.getArrayLength(jenv, ndef);
    const ndef_term = if (ndef_len > 0)
        byteArrayToBinary(jenv, env, ndef) orelse return
    else
        erts.atom(env, "nil");

    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "id"),
        erts.atom(env, "tech"),
        erts.atom(env, "ndef"),
        erts.atom(env, "max_transceive"),
    };
    const vals = [_]erts.ERL_NIF_TERM{
        id_term,
        techList(env, std.mem.sliceTo(tech_c, 0)),
        ndef_term,
        erts.enif_make_int(env, max_transceive),
    };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "nfc"), erts.atom(env, "tag"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:nfc, :response, binary}
export fn Java_io_mob_nfc_MobNfcBridge_nativeDeliverResponse(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    bytes: jni.JByteArray,
) callconv(.c) void {
    _ = cls;
    if (bytes == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const term = byteArrayToBinary(jenv, env, bytes) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "nfc"), erts.atom(env, "response"), term });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:nfc, :error, %{reason: atom, message: binary}}
export fn Java_io_mob_nfc_MobNfcBridge_nativeDeliverError(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
    reason: jni.JString,
    message: jni.JString,
) callconv(.c) void {
    _ = cls;
    if (reason == null or message == null) return;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);

    const reason_c = jenv.*.GetStringUTFChars.?(jenv, reason, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, reason, reason_c);
    const message_c = jenv.*.GetStringUTFChars.?(jenv, message, null) orelse return;
    defer jenv.*.ReleaseStringUTFChars.?(jenv, message, message_c);

    const msg_term = cStrToBinary(env, message_c) orelse return;
    const keys = [_]erts.ERL_NIF_TERM{ erts.atom(env, "reason"), erts.atom(env, "message") };
    const vals = [_]erts.ERL_NIF_TERM{ erts.enif_make_atom(env, reason_c), msg_term };
    const map = erts.makeMap(env, &keys, &vals) orelse return;
    const msg = erts.makeTuple(env, .{ erts.atom(env, "nfc"), erts.atom(env, "error"), map });
    _ = erts.enif_send(null, &pid, env, msg);
}

// {:nfc, :session_closed}
export fn Java_io_mob_nfc_MobNfcBridge_nativeDeliverClosed(
    jenv: *jni.JNIEnv,
    cls: jni.JClass,
    pid_long: jni.JLong,
) callconv(.c) void {
    _ = jenv;
    _ = cls;
    var pid = pidFromLong(pid_long);
    const env = erts.enif_alloc_env() orelse return;
    defer erts.enif_free_env(env);
    const msg = erts.makeTuple(env, .{ erts.atom(env, "nfc"), erts.atom(env, "session_closed") });
    _ = erts.enif_send(null, &pid, env, msg);
}

// ── Term-building helpers ────────────────────────────────────────────────
fn byteArrayToBinary(jenv: *jni.JNIEnv, env: ?*erts.ErlNifEnv, arr: jni.JByteArray) ?erts.ERL_NIF_TERM {
    const n_j = jni.getArrayLength(jenv, arr);
    if (n_j < 0) return null;
    const n: usize = @intCast(n_j);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(n, &bin) == 0) return null;
    if (n_j > 0) jni.getByteArrayRegion(jenv, arr, 0, n_j, @ptrCast(bin.data));
    return erts.enif_make_binary(env, &bin);
}

fn cStrToBinary(env: ?*erts.ErlNifEnv, s: [*:0]const u8) ?erts.ERL_NIF_TERM {
    const n = std.mem.len(s);
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_alloc_binary(n, &bin) == 0) return null;
    if (n > 0) @memcpy(bin.data[0..n], s[0..n]);
    return erts.enif_make_binary(env, &bin);
}

// The bridge joins Tag.getTechList() with commas (short names, e.g.
// "IsoDep,NfcA,Ndef") because JNI hands us one jstring far more cheaply than a
// String[]. Split it back into a list of binaries here so callers pattern-match
// on a list rather than re-parsing a delimiter.
const max_tech_entries = 16;

fn techList(env: ?*erts.ErlNifEnv, joined: []const u8) erts.ERL_NIF_TERM {
    var items: [max_tech_entries]erts.ERL_NIF_TERM = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, joined, ',');
    while (it.next()) |part| {
        if (part.len == 0 or n == max_tech_entries) continue;
        var bin: erts.ErlNifBinary = undefined;
        if (erts.enif_alloc_binary(part.len, &bin) == 0) continue;
        @memcpy(bin.data[0..part.len], part);
        items[n] = erts.enif_make_binary(env, &bin);
        n += 1;
    }
    return erts.makeList(env, items[0..n]);
}

// Copy a binary/iolist arg into a null-terminated buffer. Returns false when
// the argument does not fit — truncating an APDU would send a different,
// silently-wrong command to the tag.
fn binArgZ(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM, buf: []u8) bool {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) == 0 and
        erts.enif_inspect_iolist_as_binary(env, term, &bin) == 0) return false;
    if (bin.size >= buf.len) return false;
    @memcpy(buf[0..bin.size], bin.data[0..bin.size]);
    buf[bin.size] = 0;
    return true;
}

// ── NIFs ──────────────────────────────────────────────────────────────────
// Synchronous, unlike the rest: the answer is a field read on the adapter, and
// a caller asking "can I scan?" wants it inline, not as a message.
fn nif_nfc_available(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "unavailable");
    defer detachIfAttached(attached);
    const jstr: jni.JString = jenv.*.CallStaticObjectMethod.?(jenv, g_nfc_cls, g_nfc.available);
    if (jstr == null) return erts.atom(env, "unavailable");
    defer jni.deleteLocalRef(jenv, jstr);
    const status = jni.getStringUTFChars(jenv, jstr) orelse return erts.atom(env, "unavailable");
    defer jni.releaseStringUTFChars(jenv, jstr, status);
    return erts.enif_make_atom(env, status);
}

fn nif_nfc_start_session(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var jbuf: [2048]u8 = undefined;
    if (!binArgZ(env, argv[0], &jbuf)) return erts.badarg(env);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_nfc.start_session, pid, @ptrCast(&jbuf));
}

fn nif_nfc_stop_session(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    _ = argv;
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return erts.atom(env, "unavailable");
    jenv.*.CallStaticVoidMethod.?(jenv, g_nfc_cls, g_nfc.stop_session);
    detachIfAttached(attached);
    return erts.ok(env);
}

// Base16 in, so the APDU crosses as a jstring; 8 KB of hex covers a 4 KB APDU,
// well past any tag's maxTransceiveLength.
fn nif_nfc_transceive(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var hex: [8193]u8 = undefined;
    if (!binArgZ(env, argv[0], &hex)) return erts.badarg(env);
    var pid: erts.ErlNifPid = undefined;
    _ = erts.enif_self(env, &pid);
    return callBridgePidStr(env, g_nfc.transceive, pid, @ptrCast(&hex));
}

// ── NIF table + init entry point ─────────────────────────────────────────
fn nifLoad(env: ?*erts.ErlNifEnv, priv: *?*anyopaque, info: erts.ERL_NIF_TERM) callconv(.c) c_int {
    _ = env;
    _ = priv;
    _ = info;
    return 0;
}

const nif_funcs = [_]erts.ErlNifFunc{
    .{ .name = "nfc_available", .arity = 0, .fptr = nif_nfc_available, .flags = 0 },
    .{ .name = "nfc_start_session", .arity = 1, .fptr = nif_nfc_start_session, .flags = 0 },
    .{ .name = "nfc_stop_session", .arity = 0, .fptr = nif_nfc_stop_session, .flags = 0 },
    .{ .name = "nfc_transceive", .arity = 1, .fptr = nif_nfc_transceive, .flags = 0 },
};

var nif_entry: erts.ErlNifEntry = .{
    .major = erts.ERL_NIF_MAJOR_VERSION,
    .minor = erts.ERL_NIF_MINOR_VERSION,
    .name = "mob_nfc_nif",
    .num_of_funcs = nif_funcs.len,
    .funcs = &nif_funcs,
    .load = nifLoad,
    .reload = null,
    .upgrade = null,
    .unload = null,
    .vm_variant = erts.ERL_NIF_VM_VARIANT,
    .options = 1,
    .sizeof_ErlNifResourceTypeInit = erts.SIZEOF_ErlNifResourceTypeInit,
    .min_erts = erts.ERL_NIF_MIN_ERTS_VERSION,
};

pub export fn mob_nfc_nif_nif_init() callconv(.c) *erts.ErlNifEntry {
    return &nif_entry;
}
