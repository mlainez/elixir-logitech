import Config

# Configure test environment
config :logitech_receiver,
  hid_backend: LogitechReceiver.HID.MockBackend,
  auto_start_receiver_manager: false

# Reduce log noise in tests
config :logger,
  level: :warning
