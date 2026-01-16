import Config

config :logitech_receiver,
  # Device rediscovery interval (ms)
  device_discovery_interval: 5000,

  # Log all HID packets for debugging
  debug_hid_packets: false,

  # Maximum number of devices to monitor
  max_devices: 10

config :logger,
  level: :info,
  backends: [:console]

config :logger, :console,
  format: "[$level] $message\n",
  level: :info,
  metadata: [:application]
