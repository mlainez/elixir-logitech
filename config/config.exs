import Config

config :logitech_receiver,
  debug_hid_packets: false

config :logger,
  level: :error,
  backends: [:console]

config :logger, :console,
  format: "[$level] $message\n",
  level: :error,
  metadata: [:application]

# Import environment specific config
if File.exists?("config/#{config_env()}.exs") do
  import_config "#{config_env()}.exs"
end
