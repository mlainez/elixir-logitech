import Config

config :logitech_receiver,
  debug_hid_packets: false

config :logger,
  level: :warning,
  backends: [:console]

config :logger, :console,
  format: "[$level] $message\n",
  level: :warning,
  metadata: [:application]
