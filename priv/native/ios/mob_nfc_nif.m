/* mob_nfc_nif — iOS NFC tier-1 plugin NIF (Objective-C, CoreNFC).
 *
 * Both session modes run on a single NFCTagReaderSession rather than the
 * obvious pairing of NFCNDEFReaderSession for :ndef and NFCTagReaderSession
 * for :tag. NFCNDEFReaderSession never exposes a tag UID, and the Android side
 * always reports one — one session type keeps the {:nfc, :tag, _} message
 * meaning the same thing on both platforms. Every tag CoreNFC hands us
 * conforms to NFCNDEFTag, so :ndef mode just reads the message off the
 * connected tag and invalidates.
 *
 * Compiled as ObjC (-fobjc-arc) via the plugin objc-NIF path (manifest
 * lang: :objc). Self-contained: core's send helpers are private statics, so
 * this ships its own.
 *
 * Requires the com.apple.developer.nfc.readersession.formats entitlement with
 * "TAG"; without it +readingAvailable is NO and every session start reports
 * :unavailable.
 */
#import <CoreNFC/CoreNFC.h>
#import <Foundation/Foundation.h>
#include <erl_nif.h>

// ── Message helpers ───────────────────────────────────────────────────────
static ERL_NIF_TERM nfc_binary(ErlNifEnv *e, NSData *data) {
    ErlNifBinary bin;
    enif_alloc_binary(data.length, &bin);
    if (data.length > 0)
        memcpy(bin.data, data.bytes, data.length);
    return enif_make_binary(e, &bin);
}

static ERL_NIF_TERM nfc_binary_str(ErlNifEnv *e, NSString *s) {
    return nfc_binary(e, [s dataUsingEncoding:NSUTF8StringEncoding]);
}

static void nfc_send_closed(ErlNifPid pid) {
    ErlNifEnv *e = enif_alloc_env();
    ERL_NIF_TERM msg =
        enif_make_tuple2(e, enif_make_atom(e, "nfc"), enif_make_atom(e, "session_closed"));
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

static void nfc_send_error(ErlNifPid pid, const char *reason, NSString *message) {
    ErlNifEnv *e = enif_alloc_env();
    ERL_NIF_TERM keys[2] = {enif_make_atom(e, "reason"), enif_make_atom(e, "message")};
    ERL_NIF_TERM vals[2] = {enif_make_atom(e, reason), nfc_binary_str(e, message ?: @"")};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(e, keys, vals, 2, &map);
    ERL_NIF_TERM msg =
        enif_make_tuple3(e, enif_make_atom(e, "nfc"), enif_make_atom(e, "error"), map);
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

static void nfc_send_response(ErlNifPid pid, NSData *data) {
    ErlNifEnv *e = enif_alloc_env();
    ERL_NIF_TERM msg = enif_make_tuple3(e, enif_make_atom(e, "nfc"), enif_make_atom(e, "response"),
                                        nfc_binary(e, data));
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

/* ndef == nil means the tag carries no NDEF message. max_transceive is 0 on
 * iOS: CoreNFC exposes no per-tag transceive limit the way IsoDep does. */
static void nfc_send_tag(ErlNifPid pid, NSData *identifier, NSArray<NSString *> *tech,
                         NSData *ndef) {
    ErlNifEnv *e = enif_alloc_env();
    ERL_NIF_TERM tech_terms[8];
    NSUInteger n = MIN(tech.count, (NSUInteger)8);
    for (NSUInteger i = 0; i < n; i++)
        tech_terms[i] = nfc_binary_str(e, tech[i]);

    ERL_NIF_TERM keys[4] = {enif_make_atom(e, "id"), enif_make_atom(e, "tech"),
                            enif_make_atom(e, "ndef"), enif_make_atom(e, "max_transceive")};
    ERL_NIF_TERM vals[4] = {nfc_binary(e, identifier ?: [NSData data]),
                            enif_make_list_from_array(e, tech_terms, (unsigned)n),
                            ndef ? nfc_binary(e, ndef) : enif_make_atom(e, "nil"),
                            enif_make_int(e, 0)};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(e, keys, vals, 4, &map);
    ERL_NIF_TERM msg = enif_make_tuple3(e, enif_make_atom(e, "nfc"), enif_make_atom(e, "tag"), map);
    enif_send(NULL, &pid, e, msg);
    enif_free_env(e);
}

// ── NDEF re-serialisation ─────────────────────────────────────────────────
// CoreNFC hands back a parsed NFCNDEFMessage, Android hands back the raw bytes
// off the tag. The Elixir side has one decoder (MobNfc.Ndef), so re-encode the
// parsed form here rather than shipping a second, iOS-shaped record struct.
API_AVAILABLE(ios(13.0))
static NSData *nfc_encode_ndef(NFCNDEFMessage *message) {
    if (!message || message.records.count == 0)
        return nil;
    NSMutableData *out = [NSMutableData data];
    NSUInteger count = message.records.count;
    for (NSUInteger i = 0; i < count; i++) {
        NFCNDEFPayload *rec = message.records[i];
        NSUInteger payload_len = rec.payload.length;
        NSUInteger id_len = rec.identifier.length;
        BOOL sr = payload_len < 256;

        uint8_t header = (uint8_t)(rec.typeNameFormat & 0x07);
        if (i == 0)
            header |= 0x80; /* MB */
        if (i == count - 1)
            header |= 0x40; /* ME */
        if (sr)
            header |= 0x10; /* SR */
        if (id_len > 0)
            header |= 0x08; /* IL */
        [out appendBytes:&header length:1];

        uint8_t type_len = (uint8_t)MIN(rec.type.length, (NSUInteger)255);
        [out appendBytes:&type_len length:1];

        if (sr) {
            uint8_t len8 = (uint8_t)payload_len;
            [out appendBytes:&len8 length:1];
        } else {
            uint32_t len32 = CFSwapInt32HostToBig((uint32_t)payload_len);
            [out appendBytes:&len32 length:4];
        }
        if (id_len > 0) {
            uint8_t id8 = (uint8_t)MIN(id_len, (NSUInteger)255);
            [out appendBytes:&id8 length:1];
        }
        [out appendData:rec.type];
        if (id_len > 0)
            [out appendData:rec.identifier];
        [out appendData:rec.payload];
    }
    return out;
}

// ── Session state ─────────────────────────────────────────────────────────
@interface MobNfcDelegate : NSObject <NFCTagReaderSessionDelegate>
@property(nonatomic) ErlNifPid pid;
@property(nonatomic, copy) NSString *mode;
/* Connecting to a tag fails constantly in normal use — a hand shifts a
 * millimetre and the field drops. Ending the session on the first such failure
 * closes the scan sheet and makes the user start over; restartPolling keeps
 * the sheet up and lets them simply present the tag again. Bounded so a tag
 * that genuinely cannot be read still reports an error instead of looping
 * until the 60 s system timeout. */
@property(nonatomic) NSInteger retriesLeft;
@end

/* :ndef mode runs on NFCNDEFReaderSession instead of the tag session above.
 *
 * The tag session was originally used for both modes so that {:nfc, :tag, _}
 * always carried a UID, which NFCNDEFReaderSession does not hand over. That
 * cost more than it bought: an EM4425 (em|echo-V, NFC Forum Type 5) that
 * NFC Tools reads on the same phone was never discovered by a tag session
 * polling ISO 15693. iOS runs its own discovery sequence for an NDEF session,
 * and it finds tags the raw ISO 15693 inventory does not.
 *
 * The UID is recovered where it can be: the objects an NDEF session hands over
 * do conform to the concrete tag protocols in practice, so a conformance check
 * gets the identifier back. It falls back to empty rather than failing. */
API_AVAILABLE(ios(13.0))
@interface MobNfcNdefDelegate : NSObject <NFCNDEFReaderSessionDelegate>
@property(nonatomic) ErlNifPid pid;
@property(nonatomic) NSInteger retriesLeft;
@end

static const NSInteger kMobNfcMaxRetries = 3;

API_AVAILABLE(ios(13.0))
static NFCTagReaderSession *g_session = nil;
static MobNfcDelegate *g_delegate = nil;
API_AVAILABLE(ios(13.0))
static NFCNDEFReaderSession *g_ndef_session = nil;
static MobNfcNdefDelegate *g_ndef_delegate = nil;
API_AVAILABLE(ios(13.0))
static id<NFCTag> g_tag = nil;

/* CoreNFC callbacks and the NIFs both touch the globals above — the NIFs from a
 * BEAM scheduler thread, the callbacks from CoreNFC's own queue. One serial
 * queue owns them so neither has to reason about the other's thread. */
static dispatch_queue_t mob_nfc_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      q = dispatch_queue_create("dev.mob.nfc", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

/* Maps the :polling list from Elixir onto CoreNFC's mask. An empty or
 * unrecognised list falls back to ISO 14443 rather than to zero, which would
 * make the session initialiser throw. */
API_AVAILABLE(ios(13.0))
static NFCPollingOption nfc_polling_option(NSArray *names) {
    NFCPollingOption option = 0;
    for (id name in names) {
        if (![name isKindOfClass:[NSString class]])
            continue;
        if ([name isEqualToString:@"iso14443"])
            option |= NFCPollingISO14443;
        else if ([name isEqualToString:@"iso15693"])
            option |= NFCPollingISO15693;
        else if ([name isEqualToString:@"iso18092"])
            option |= NFCPollingISO18092;
    }
    return option == 0 ? NFCPollingISO14443 : option;
}

/* iOS files Ultralight, Plus, DESFire and NTAG 424 under one tag type,
 * NFCTagTypeMiFare, even though they answer to completely different command
 * sets — a Type 2 READ to a DESFire comes back 6700, "wrong length". Android
 * distinguishes them in its tech list, so a caller written against Android's
 * names would silently pick the wrong command here. NFCMiFareTag knows the
 * family; report it, using Android's spelling so the same tech check works on
 * both platforms. A DESFire is listed as "IsoDep" for the same reason: that is
 * what Android calls it, and it is what the tag actually speaks. */
API_AVAILABLE(ios(13.0))
static NSArray<NSString *> *nfc_mifare_tech_names(id<NFCMiFareTag> tag) {
    switch (tag.mifareFamily) {
    case NFCMiFareUltralight:
        return @[ @"MifareUltralight", @"MiFare", @"ISO14443" ];
    case NFCMiFareDESFire:
        return @[ @"IsoDep", @"MiFareDESFire", @"MiFare", @"ISO14443" ];
    case NFCMiFarePlus:
        return @[ @"MiFarePlus", @"MiFare", @"ISO14443" ];
    default:
        return @[ @"MiFare", @"ISO14443" ];
    }
}

API_AVAILABLE(ios(13.0))
static NSArray<NSString *> *nfc_tech_names(id<NFCTag> tag) {
    switch (tag.type) {
    case NFCTagTypeISO7816Compatible:
        return @[ @"ISO7816", @"ISO14443" ];
    case NFCTagTypeMiFare:
        return nfc_mifare_tech_names((id<NFCMiFareTag>)tag);
    case NFCTagTypeFeliCa:
        return @[ @"FeliCa" ];
    case NFCTagTypeISO15693:
        return @[ @"ISO15693" ];
    default:
        return @[ @"Unknown" ];
    }
}

API_AVAILABLE(ios(13.0))
static NSData *nfc_tag_identifier(id<NFCTag> tag) {
    if (tag.type == NFCTagTypeMiFare)
        return [(id<NFCMiFareTag>)tag identifier];
    if (tag.type == NFCTagTypeISO7816Compatible)
        return [(id<NFCISO7816Tag>)tag identifier];
    if (tag.type == NFCTagTypeISO15693)
        return [(id<NFCISO15693Tag>)tag identifier];
    if (tag.type == NFCTagTypeFeliCa)
        return [(id<NFCFeliCaTag>)tag currentIDm];
    return [NSData data];
}

/* Tear down whatever is live. Runs on mob_nfc_queue. */
API_AVAILABLE(ios(13.0))
static void nfc_teardown(NSString *invalidate_message) {
    g_tag = nil;
    if (g_session) {
        if (invalidate_message.length > 0)
            [g_session invalidateSessionWithErrorMessage:invalidate_message];
        else
            [g_session invalidateSession];
        g_session = nil;
    }
    if (g_ndef_session) {
        if (invalidate_message.length > 0)
            [g_ndef_session invalidateSessionWithErrorMessage:invalidate_message];
        else
            [g_ndef_session invalidateSession];
        g_ndef_session = nil;
    }
    g_delegate = nil;
    g_ndef_delegate = nil;
}

/* An NDEF session yields id<NFCNDEFTag>, which carries no identifier. The
 * concrete objects behind it do implement the technology protocols, so ask. */
API_AVAILABLE(ios(13.0))
static NSData *nfc_ndef_tag_identifier(id<NFCNDEFTag> tag) {
    if ([tag conformsToProtocol:@protocol(NFCISO15693Tag)])
        return [(id<NFCISO15693Tag>)tag identifier];
    if ([tag conformsToProtocol:@protocol(NFCMiFareTag)])
        return [(id<NFCMiFareTag>)tag identifier];
    if ([tag conformsToProtocol:@protocol(NFCISO7816Tag)])
        return [(id<NFCISO7816Tag>)tag identifier];
    return [NSData data];
}

API_AVAILABLE(ios(13.0))
static NSArray<NSString *> *nfc_ndef_tech_names(id<NFCNDEFTag> tag) {
    if ([tag conformsToProtocol:@protocol(NFCISO15693Tag)])
        return @[ @"ISO15693", @"NDEF" ];
    if ([tag conformsToProtocol:@protocol(NFCMiFareTag)])
        return [nfc_mifare_tech_names((id<NFCMiFareTag>)tag) arrayByAddingObject:@"NDEF"];
    if ([tag conformsToProtocol:@protocol(NFCISO7816Tag)])
        return @[ @"ISO7816", @"ISO14443", @"NDEF" ];
    return @[ @"NDEF" ];
}

@implementation MobNfcDelegate

- (void)tagReaderSessionDidBecomeActive:(NFCTagReaderSession *)session {
    (void)session;
}

- (void)tagReaderSession:(NFCTagReaderSession *)session
    didInvalidateWithError:(NSError *)error {
    (void)session;
    ErlNifPid pid = self.pid;
    /* Every session ending comes through here — a user cancel, the 60 s
     * expiry, AND a configuration the OS refuses (a polling option whose
     * Info.plist key is missing invalidates the session before the scan sheet
     * even appears). Reporting all of them as a bare session_closed hides that
     * last kind completely: the caller sits waiting for a tag that the OS
     * never started looking for. So only the two ordinary endings are silent;
     * anything else reports an error first. */
    BOOL ordinary = [error.domain isEqualToString:NFCErrorDomain] &&
                    (error.code == NFCReaderSessionInvalidationErrorUserCanceled ||
                     error.code == NFCReaderSessionInvalidationErrorSessionTimeout ||
                     error.code == NFCReaderSessionInvalidationErrorFirstNDEFTagRead);
    if (error && !ordinary)
        nfc_send_error(pid, "session_invalidated", error.localizedDescription);

    dispatch_async(mob_nfc_queue(), ^{
      g_tag = nil;
      g_session = nil;
      g_delegate = nil;
      nfc_send_closed(pid);
    });
}

- (void)tagReaderSession:(NFCTagReaderSession *)session
           didDetectTags:(NSArray<__kindof id<NFCTag>> *)tags {
    id<NFCTag> tag = tags.firstObject;
    if (!tag) {
        return;
    }
    ErlNifPid pid = self.pid;
    BOOL ndef_mode = [self.mode isEqualToString:@"ndef"];
    __weak MobNfcDelegate *weak_self = self;

    [session connectToTag:tag
        completionHandler:^(NSError *_Nullable error) {
          if (error) {
              [weak_self retryOrFail:session
                              reason:"tag_lost"
                             message:error.localizedDescription];
              return;
          }

          NSData *identifier = nfc_tag_identifier(tag);
          NSArray<NSString *> *tech = nfc_tech_names(tag);

          if (!ndef_mode) {
              dispatch_async(mob_nfc_queue(), ^{
                g_tag = tag;
              });
              nfc_send_tag(pid, identifier, tech, nil);
              return;
          }

          id<NFCNDEFTag> ndef_tag = (id<NFCNDEFTag>)tag;
          /* Ask before reading. A tag with no NDEF structure at all answers
           * NotSupported here, which is an answer — not a failure worth
           * retrying. Going straight to readNDEF would make that case
           * indistinguishable from a tag that slipped out of the field, and
           * retrying it would burn the whole retry budget on a tag that will
           * never have anything to give. */
          [ndef_tag queryNDEFStatusWithCompletionHandler:^(NFCNDEFStatus status,
                                                           NSUInteger capacity,
                                                           NSError *_Nullable status_error) {
            (void)capacity;
            if (status_error) {
                [weak_self retryOrFail:session
                                reason:"tag_lost"
                               message:status_error.localizedDescription];
                return;
            }
            if (status == NFCNDEFStatusNotSupported) {
                nfc_send_tag(pid, identifier, tech, nil);
                dispatch_async(mob_nfc_queue(), ^{
                  nfc_teardown(nil);
                });
                return;
            }

            [ndef_tag readNDEFWithCompletionHandler:^(NFCNDEFMessage *_Nullable message,
                                                      NSError *_Nullable read_error) {
              /* The tag says it holds NDEF, so a read failure here really is a
               * lost field — worth another try. A formatted but empty tag
               * reports zero-length rather than failing, and lands on the
               * ndef: nil path below. */
              if (read_error && read_error.code != NFCNdefReaderSessionErrorZeroLengthMessage) {
                  [weak_self retryOrFail:session
                                  reason:"tag_lost"
                                 message:read_error.localizedDescription];
                  return;
              }
              nfc_send_tag(pid, identifier, tech, read_error ? nil : nfc_encode_ndef(message));
              dispatch_async(mob_nfc_queue(), ^{
                nfc_teardown(nil);
              });
            }];
          }];
        }];
}

/* Keep the scan sheet up and poll again, until the budget runs out. */
- (void)retryOrFail:(NFCTagReaderSession *)session
             reason:(const char *)reason
            message:(NSString *)message {
    if (self.retriesLeft > 0) {
        self.retriesLeft--;
        session.alertMessage = @"Hold the tag still against the top of the phone";
        [session restartPolling];
        return;
    }
    nfc_send_error(self.pid, reason, message);
    dispatch_async(mob_nfc_queue(), ^{
      nfc_teardown(@"Could not read the tag");
    });
}

@end

@implementation MobNfcNdefDelegate

/* Required by the protocol, and never used: implementing didDetectTags: makes
 * CoreNFC deliver tags rather than already-parsed messages, which is what lets
 * this report a UID alongside the payload. */
- (void)readerSession:(NFCNDEFReaderSession *)session
       didDetectNDEFs:(NSArray<NFCNDEFMessage *> *)messages {
    (void)session;
    (void)messages;
}

- (void)readerSession:(NFCNDEFReaderSession *)session
        didDetectTags:(NSArray<__kindof id<NFCNDEFTag>> *)tags {
    id<NFCNDEFTag> tag = tags.firstObject;
    if (!tag)
        return;
    ErlNifPid pid = self.pid;
    __weak MobNfcNdefDelegate *weak_self = self;

    [session connectToTag:tag
        completionHandler:^(NSError *_Nullable error) {
          if (error) {
              [weak_self retryOrFail:session
                              reason:"tag_lost"
                             message:error.localizedDescription];
              return;
          }

          NSData *identifier = nfc_ndef_tag_identifier(tag);
          NSArray<NSString *> *tech = nfc_ndef_tech_names(tag);

          [tag queryNDEFStatusWithCompletionHandler:^(NFCNDEFStatus status, NSUInteger capacity,
                                                      NSError *_Nullable status_error) {
            (void)capacity;
            if (status_error) {
                [weak_self retryOrFail:session
                                reason:"tag_lost"
                               message:status_error.localizedDescription];
                return;
            }
            if (status == NFCNDEFStatusNotSupported) {
                nfc_send_tag(pid, identifier, tech, nil);
                dispatch_async(mob_nfc_queue(), ^{
                  nfc_teardown(nil);
                });
                return;
            }
            [tag readNDEFWithCompletionHandler:^(NFCNDEFMessage *_Nullable message,
                                                 NSError *_Nullable read_error) {
              if (read_error && read_error.code != NFCNdefReaderSessionErrorZeroLengthMessage) {
                  [weak_self retryOrFail:session
                                  reason:"tag_lost"
                                 message:read_error.localizedDescription];
                  return;
              }
              nfc_send_tag(pid, identifier, tech, read_error ? nil : nfc_encode_ndef(message));
              dispatch_async(mob_nfc_queue(), ^{
                nfc_teardown(nil);
              });
            }];
          }];
        }];
}

- (void)retryOrFail:(NFCNDEFReaderSession *)session
             reason:(const char *)reason
            message:(NSString *)message {
    if (self.retriesLeft > 0) {
        self.retriesLeft--;
        session.alertMessage = @"Hold the tag still against the top of the phone";
        [session restartPolling];
        return;
    }
    nfc_send_error(self.pid, reason, message);
    dispatch_async(mob_nfc_queue(), ^{
      nfc_teardown(@"Could not read the tag");
    });
}

- (void)readerSession:(NFCNDEFReaderSession *)session
    didInvalidateWithError:(NSError *)error {
    (void)session;
    ErlNifPid pid = self.pid;
    BOOL ordinary = [error.domain isEqualToString:NFCErrorDomain] &&
                    (error.code == NFCReaderSessionInvalidationErrorUserCanceled ||
                     error.code == NFCReaderSessionInvalidationErrorSessionTimeout ||
                     error.code == NFCReaderSessionInvalidationErrorFirstNDEFTagRead);
    if (error && !ordinary)
        nfc_send_error(pid, "session_invalidated", error.localizedDescription);

    dispatch_async(mob_nfc_queue(), ^{
      g_ndef_session = nil;
      g_ndef_delegate = nil;
      nfc_send_closed(pid);
    });
}

@end

// ── NIFs ──────────────────────────────────────────────────────────────────
static ERL_NIF_TERM nif_nfc_available(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    if (@available(iOS 13.0, *)) {
        /* +readingAvailable is NO both on a device without the NFC radio and on
         * one whose app is missing the reader-session entitlement — CoreNFC
         * draws no distinction, and there is no user-facing NFC switch on iOS,
         * so :disabled is never reported here. */
        return enif_make_atom(env, NFCTagReaderSession.readingAvailable ? "ok" : "unavailable");
    }
    return enif_make_atom(env, "unavailable");
}

static ERL_NIF_TERM nif_nfc_start_session(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    ErlNifBinary json;
    if (!enif_inspect_binary(env, argv[0], &json) &&
        !enif_inspect_iolist_as_binary(env, argv[0], &json))
        return enif_make_badarg(env);

    ErlNifPid pid;
    enif_self(env, &pid);

    NSData *data = [NSData dataWithBytes:json.data length:json.size];
    NSDictionary *opts = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSString *mode = opts[@"mode"] ?: @"ndef";
    NSString *message = opts[@"message"] ?: @"";
    double timeout_ms = [opts[@"timeout_ms"] doubleValue];
    NSArray *polling = opts[@"polling"];

    if (@available(iOS 13.0, *)) {
        if (!NFCTagReaderSession.readingAvailable) {
            nfc_send_error(pid, "unavailable",
                           @"NFC tag reading is unavailable — check the device and the "
                           @"com.apple.developer.nfc.readersession.formats entitlement");
            return enif_make_atom(env, "ok");
        }
        if ([mode isEqualToString:@"ndef"]) {
            dispatch_async(mob_nfc_queue(), ^{
              nfc_teardown(nil);
              MobNfcNdefDelegate *delegate = [[MobNfcNdefDelegate alloc] init];
              delegate.pid = pid;
              delegate.retriesLeft = kMobNfcMaxRetries;
              /* invalidateAfterFirstRead:NO so a failed read can restartPolling
               * instead of ending the session under the user's finger. */
              NFCNDEFReaderSession *session =
                  [[NFCNDEFReaderSession alloc] initWithDelegate:delegate
                                                           queue:nil
                                        invalidateAfterFirstRead:NO];
              if (!session) {
                  nfc_send_error(pid, "unavailable", @"could not create an NFC reader session");
                  return;
              }
              if (message.length > 0)
                  session.alertMessage = message;
              g_ndef_delegate = delegate;
              g_ndef_session = session;
              [session beginSession];

              if (timeout_ms > 0) {
                  dispatch_after(
                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout_ms * NSEC_PER_MSEC)),
                      mob_nfc_queue(), ^{
                        if (g_ndef_session == session) {
                            nfc_send_error(pid, "timeout", @"no tag presented");
                            nfc_teardown(@"No tag found");
                        }
                      });
              }
            });
            return enif_make_atom(env, "ok");
        }

        dispatch_async(mob_nfc_queue(), ^{
          nfc_teardown(nil);
          MobNfcDelegate *delegate = [[MobNfcDelegate alloc] init];
          delegate.pid = pid;
          delegate.mode = mode;
          delegate.retriesLeft = kMobNfcMaxRetries;
          /* Caller-chosen, defaulting to ISO 14443 alone (see MobNfc's
           * :polling doc): the reader round-robins across the technologies it
           * polls, so every extra one slows detection. NFCPollingISO18092
           * (FeliCa) additionally needs
           * com.apple.developer.nfc.readersession.felica.systemcodes in
           * Info.plist — without it nfcd invalidates the session before it
           * starts polling and the scan sheet never appears. */
          NFCTagReaderSession *session =
              [[NFCTagReaderSession alloc] initWithPollingOption:nfc_polling_option(polling)
                                                        delegate:delegate
                                                           queue:nil];
          if (!session) {
              nfc_send_error(pid, "unavailable", @"could not create an NFC reader session");
              return;
          }
          if (message.length > 0)
              session.alertMessage = message;
          g_delegate = delegate;
          g_session = session;
          [session beginSession];

          if (timeout_ms > 0) {
              dispatch_after(
                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout_ms * NSEC_PER_MSEC)),
                  mob_nfc_queue(), ^{
                    /* Only fires while still hunting: an open :tag conversation
                     * has g_tag set and must not be cut off mid-exchange. */
                    if (g_session == session && g_tag == nil) {
                        nfc_send_error(pid, "timeout", @"no tag presented");
                        nfc_teardown(@"No tag found");
                    }
                  });
          }
        });
        return enif_make_atom(env, "ok");
    }
    nfc_send_error(pid, "unavailable", @"CoreNFC requires iOS 13 or later");
    return enif_make_atom(env, "ok");
}

static ERL_NIF_TERM nif_nfc_stop_session(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    if (@available(iOS 13.0, *)) {
        dispatch_async(mob_nfc_queue(), ^{
          /* No session_closed here: invalidateSession triggers the delegate's
           * didInvalidateWithError, which sends it. */
          nfc_teardown(nil);
        });
    }
    return enif_make_atom(env, "ok");
}

/* Hex in (see mob_nfc_nif.erl for why), raw bytes out. */
static NSData *nfc_decode_hex(ErlNifBinary hex) {
    if (hex.size % 2 != 0)
        return nil;
    NSMutableData *out = [NSMutableData dataWithLength:hex.size / 2];
    uint8_t *bytes = out.mutableBytes;
    for (size_t i = 0; i < hex.size / 2; i++) {
        int hi = 0, lo = 0;
        for (int half = 0; half < 2; half++) {
            uint8_t c = hex.data[i * 2 + half];
            int v;
            if (c >= '0' && c <= '9')
                v = c - '0';
            else if (c >= 'A' && c <= 'F')
                v = c - 'A' + 10;
            else if (c >= 'a' && c <= 'f')
                v = c - 'a' + 10;
            else
                return nil;
            if (half == 0)
                hi = v;
            else
                lo = v;
        }
        bytes[i] = (uint8_t)((hi << 4) | lo);
    }
    return out;
}

static ERL_NIF_TERM nif_nfc_transceive(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    ErlNifBinary hex;
    if (!enif_inspect_binary(env, argv[0], &hex) &&
        !enif_inspect_iolist_as_binary(env, argv[0], &hex))
        return enif_make_badarg(env);

    ErlNifPid pid;
    enif_self(env, &pid);
    NSData *apdu = nfc_decode_hex(hex);
    if (!apdu) {
        nfc_send_error(pid, "badarg", @"APDU is not valid base16");
        return enif_make_atom(env, "ok");
    }

    if (@available(iOS 13.0, *)) {
        dispatch_async(mob_nfc_queue(), ^{
          id<NFCTag> tag = g_tag;
          if (!tag) {
              nfc_send_error(pid, "no_tag",
                             @"no connected tag — start a :tag session and wait for "
                             @"{:nfc, :tag, _}");
              return;
          }
          if (tag.type == NFCTagTypeMiFare) {
              /* Raw passthrough. NTAG 424 DNA / DESFire arrive here, and their
               * native command set is not always a well-formed ISO 7816 APDU —
               * sendMiFareCommand does not try to parse it. */
              [(id<NFCMiFareTag>)tag
                  sendMiFareCommand:apdu
                  completionHandler:^(NSData *_Nonnull response, NSError *_Nullable error) {
                    if (error)
                        nfc_send_error(pid, "tag_lost", error.localizedDescription);
                    else
                        nfc_send_response(pid, response);
                  }];
              return;
          }
          if (tag.type == NFCTagTypeISO7816Compatible) {
              NFCISO7816APDU *parsed = [[NFCISO7816APDU alloc] initWithData:apdu];
              if (!parsed) {
                  nfc_send_error(pid, "badarg", @"not a well-formed ISO 7816 APDU");
                  return;
              }
              [(id<NFCISO7816Tag>)tag
                  sendCommandAPDU:parsed
                completionHandler:^(NSData *_Nonnull response, uint8_t sw1, uint8_t sw2,
                                    NSError *_Nullable error) {
                  if (error) {
                      nfc_send_error(pid, "tag_lost", error.localizedDescription);
                      return;
                  }
                  /* Re-attach SW1SW2: the caller gets one binary here and on
                   * Android, where IsoDep never splits them off. */
                  NSMutableData *full = [NSMutableData dataWithData:response];
                  [full appendBytes:&sw1 length:1];
                  [full appendBytes:&sw2 length:1];
                  nfc_send_response(pid, full);
                }];
              return;
          }
          if (tag.type == NFCTagTypeISO15693) {
              if (@available(iOS 14.0, *)) {
                  /* ISO 15693 has no APDUs. Its request frame is one flags
                   * byte, one command byte, then data — which is exactly the
                   * frame Android's NfcV.transceive takes whole, so callers
                   * write the same bytes for both platforms and this splits
                   * them apart for CoreNFC's typed API. */
                  const uint8_t *frame = apdu.bytes;
                  if (apdu.length < 2) {
                      nfc_send_error(pid, "badarg",
                                     @"an ISO 15693 request needs at least a flags byte and a "
                                     @"command byte");
                      return;
                  }
                  NSData *payload = [apdu subdataWithRange:NSMakeRange(2, apdu.length - 2)];
                  [(id<NFCISO15693Tag>)tag
                      sendRequestWithFlag:frame[0]
                              commandCode:frame[1]
                                     data:payload.length > 0 ? payload : nil
                        completionHandler:^(NFCISO15693ResponseFlag response_flag,
                                            NSData *_Nullable response, NSError *_Nullable error) {
                          if (error) {
                              nfc_send_error(pid, "tag_lost", error.localizedDescription);
                              return;
                          }
                          /* Re-attach the response flag as the leading byte:
                           * NfcV.transceive returns it that way on Android. */
                          uint8_t flag_byte = (uint8_t)response_flag;
                          NSMutableData *full = [NSMutableData dataWithBytes:&flag_byte length:1];
                          if (response)
                              [full appendData:response];
                          nfc_send_response(pid, full);
                        }];
                  return;
              }
              nfc_send_error(pid, "unsupported_tag",
                             @"raw ISO 15693 exchange requires iOS 14 or later");
              return;
          }
          nfc_send_error(pid, "unsupported_tag",
                         @"connected tag supports none of MiFare, ISO 7816 or ISO 15693 commands");
        });
    }
    return enif_make_atom(env, "ok");
}

// ── Registration ──────────────────────────────────────────────────────────
static ErlNifFunc nif_funcs[] = {
    {"nfc_available", 0, nif_nfc_available, 0},
    {"nfc_start_session", 1, nif_nfc_start_session, 0},
    {"nfc_stop_session", 0, nif_nfc_stop_session, 0},
    {"nfc_transceive", 1, nif_nfc_transceive, 0},
};

ERL_NIF_INIT(mob_nfc_nif, nif_funcs, NULL, NULL, NULL, NULL)
