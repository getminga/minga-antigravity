defmodule MingaAntigravity.MixProject do
  use Mix.Project

  @source_url "https://github.com/getminga/minga-antigravity"

  def project do
    [
      app: :minga_antigravity,
      version: "0.2.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description: "Google Antigravity CLI (agy acp) agent provider extension for Minga.",
      source_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        extras: ["README.md"]
      ],
      dialyzer: [plt_core_path: "priv/plts", plt_local_path: "priv/plts"],
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp deps do
    [
      {:minga_sdk, "~> 0.2.1"},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end
end
