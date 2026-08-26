%{
  name: :mob_nfc,
  mob_version: "~> 0.7",
  plugin_spec_version: 1,
  # Demo screen the host auto-lists via Mob.Plugins.screens/0. Drop this entry
  # (and lib/mob_nfc/demo_screen.ex) in an app that ships its own UI.
  screens: [
    %{module: MobNfc.DemoScreen, default_route: "/mob_nfc/demo"}
  ],
  nifs: [
    # iOS: Objective-C NIF over CoreNFC — NFCNDEFReaderSession for :ndef mode,
    # NFCTagReaderSession (.iso14443) for :tag mode + sendCommandAPDU.
    %{module: :mob_nfc_nif, native_dir: "priv/native/ios", lang: :objc, platform: :ios},
    # Android: zig NIF bridging to NfcAdapter.enableReaderMode via the Kotlin
    # MobNfcBridge (Ndef + IsoDep).
    %{module: :mob_nfc_nif, native_dir: "priv/native/jni", lang: :zig, platform: :android}
  ],
  # No :permissions entry on purpose. android.permission.NFC is an install-time
  # "normal" permission — never granted at runtime — and iOS shows its own
  # system sheet when a reader session starts, with no TCC prompt to request.
  android: %{
    bridge_kt: "priv/native/android/MobNfcBridge.kt",
    bridge_class: "io.mob.nfc.MobNfcBridge",
    permissions: ["android.permission.NFC"]
  },
  ios: %{
    frameworks: ["CoreNFC"],
    plist_keys: %{
      "NFCReaderUsageDescription" => "NFC is used to read tags held near the device."
    }
  },
  # Manual host steps the plugin manifest cannot contribute; printed on every
  # `mix mob.deploy --native` of the host.
  host_requirements: [
    "iOS: CoreNFC needs the Near Field Communication Tag Reading capability on " <>
      "the App ID, and ios/<app>.entitlements must carry " <>
      ~s(<key>com.apple.developer.nfc.readersession.formats</key> with <array><string>NDEF</string><string>TAG</string></array>. ) <>
      "Without it every session fails with :unavailable.",
    "iOS: raw APDU (MobNfc.transceive/2) against an ISO 7816 applet also needs " <>
      ~s(Info.plist key com.apple.developer.nfc.readersession.iso7816.select-identifiers ) <>
      "listing the AIDs you select; tags whose AID is absent are never handed to the session.",
    "Android: reader mode is bound to the foreground Activity. A session started " <>
      "while the app is backgrounded delivers nothing — start it from a visible screen."
  ]
}
