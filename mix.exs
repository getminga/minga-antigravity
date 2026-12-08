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
      description: "Google Antigravity CLI (agy acp) agent provider extension for Minga.",
      source_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        extras: ["README.md"],
        skip_code_autolink_to: [
          "Minga.Extension.Providers",
          "MingaAgent.Provider",
          "MingaAgent.Event"
        ]
      ],
      dialyzer: [plt_core_path: "priv/plts", plt_local_path: "priv/plts"],
      deps: deps()
    ]
  end

  def cli do
    [
      preferred_envs: [
        dialyzer: :test
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(env) when env in [:dev, :test], do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE)
    ]
  end

  defp deps do
    [
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end
end
