defmodule MobNfc.MixProject do
  use Mix.Project

  @source_url "https://github.com/ChristopheBelpaire/mob_nfc"
  @version "0.1.0"

  def project do
    [
      app: :mob_nfc,
      version: @version,
      elixir: "~> 1.17",
      deps: deps(),
      description: "NFC tag reading (NDEF) and raw ISO-DEP / ISO 7816 APDU exchange for Mob apps",
      package: package(),
      docs: [main: "readme", extras: ["README.md"]],
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:mob, "~> 0.7"},
      # Test-only: the manifest tests run the real pre-publish validator.
      {:mob_dev, "~> 0.6", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      # The native sources + manifest must ship in the package — the host's
      # native build compiles them from deps/<plugin>/priv.
      files: ~w(lib src priv mix.exs README* CHANGELOG* LICENSE*)
    ]
  end
end
