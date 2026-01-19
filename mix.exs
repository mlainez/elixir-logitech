defmodule LogitechReceiver.MixProject do
  use Mix.Project

  def project do
    [
      app: :logitech_receiver,
      version: "0.1.0",
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      description: description(),
      package: package(),
      docs: docs(),
      source_url: "https://github.com/mlainez/elixir_logitech",
      homepage_url: "https://github.com/mlainez/elixir_logitech",
      deps: deps(),
      compilers: [:elixir_make] ++ Mix.compilers(),
      make_clean: ["clean"],
      elixirc_paths: elixirc_paths(Mix.env())
    ]
  end

  # Specifies which paths to compile per environment
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      extra_applications: [:logger],
      mod: {LogitechReceiver.Application, []}
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:elixir_make, "~> 0.8", runtime: false},
      {:ex_doc, "~> 0.31", only: :dev},
      {:dialyxir, "~> 1.4", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: :dev},
      {:mox, "~> 1.1", only: :test}
    ]
  end

  defp description do
    "HID++ activity monitor for Logitech Bolt/Unifying receivers"
  end

  defp package do
    [
      licenses: ["GPL-2.0"],
      links: %{
        "GitHub" => "https://github.com/mlainez/elixir_logitech"
      }
    ]
  end

  defp docs do
    [
      main: "README",
      extras: ["README.md"]
    ]
  end
end
