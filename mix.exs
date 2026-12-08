defmodule MingaAntigravity.MixProject do
  use Mix.Project

  @source_url "https://github.com/getminga/minga-antigravity"

  def project do
    [
      app: :minga_antigravity,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      description:
        "Unofficial Google Antigravity CLI (agy acp) agent provider extension for Minga.",
      source_url: @source_url,
      package: package(),
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE)
    ]
  end

  defp deps, do: []
end
