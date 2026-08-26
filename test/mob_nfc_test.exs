defmodule MobNfcTest do
  use ExUnit.Case, async: true

  doctest MobNfc.Ndef

  @plugin_dir Path.expand("..", __DIR__)
  @manifest_path Path.join(@plugin_dir, "priv/mob_plugin.exs")

  describe "manifest" do
    setup do
      {manifest, _} = Code.eval_file(@manifest_path)
      %{manifest: manifest}
    end

    test "declares the required keys", %{manifest: m} do
      assert m.name == :mob_nfc
      assert is_binary(m.mob_version)
      assert is_integer(m.plugin_spec_version)
    end

    test "every NIF entry has a loadable stub module and an existing native_dir", %{manifest: m} do
      for %{module: nif_mod, native_dir: dir} <- m.nifs do
        assert Code.ensure_loaded?(nif_mod), "src/#{nif_mod}.erl stub missing or broken"
        assert File.dir?(Path.join(@plugin_dir, dir)), "#{dir} missing"
      end
    end

    test "covers both platforms", %{manifest: m} do
      assert Enum.sort(Enum.map(m.nifs, & &1.platform)) == [:android, :ios]
    end

    test "the Android bridge file the manifest names exists", %{manifest: m} do
      assert File.regular?(Path.join(@plugin_dir, m.android.bridge_kt))
    end

    test "every screen module the manifest references compiles", %{manifest: m} do
      for %{module: screen_mod} <- m.screens do
        assert Code.ensure_loaded?(screen_mod)
      end
    end
  end

  describe "session_opts/1" do
    test "defaults to an ndef session with a 20s timeout, polling both keyless technologies" do
      assert MobNfc.session_opts([]) == %{
               "mode" => "ndef",
               "message" => "Hold your phone near the NFC tag",
               "timeout_ms" => 20_000,
               "polling" => ["iso14443", "iso15693"]
             }
    end

    test "narrowing the polling list is honoured" do
      assert %{"polling" => ["iso14443"]} = MobNfc.session_opts(polling: [:iso14443])
    end

    test "serialises the polling list as strings" do
      assert %{"polling" => ["iso14443", "iso18092"]} =
               MobNfc.session_opts(polling: [:iso14443, :iso18092])
    end

    test "serialises the mode atom as a string" do
      assert %{"mode" => "tag"} = MobNfc.session_opts(mode: :tag)
    end

    test "passes a zero timeout through rather than falling back to the default" do
      assert %{"timeout_ms" => 0} = MobNfc.session_opts(timeout_ms: 0)
    end
  end
end
