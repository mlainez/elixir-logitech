# LogitechReceiver - Elixir Implementation

Elixir implementation to detect Logitech device activity on Unifying and Bolt wireless receivers.

## About

This project provides a system to monitor Logitech peripherals connected through a receiver, with support for:

- ✅ **Activity detection**: Quickly identify which device is active
- ✅ **Real-time notifications**: Listen for device status changes
- ✅ **Multi-receiver**: Handle multiple receivers in parallel
- ✅ **Bolt & Unifying**: Automatic detection and support for both receiver types
- ✅ **Concurrent**: GenServer-based architecture for optimal performance
- ✅ **C NIF**: POSIX HID raw I/O for maximum throughput

## Architecture

### Main Modules

```
LogitechReceiver/
├── hidpp.ex                    # HID++ protocol constants
├── hid.ex                      # Low-level communication via C NIF
├── config.ex                   # Configuration helpers
├── notification_listener.ex    # Notification listener GenServer
├── receiver.ex                 # Receiver GenServer (manages one receiver)
├── receiver_manager.ex         # Receiver lifecycle management
└── application.ex              # Application entrypoint

c_src/
└── hid_nif.c                   # NIF for POSIX raw HID I/O
```

## HID++ Protocol

### How activity detection works

The system relies on HID++ 2.0 notifications to detect activity:

#### **WIRELESS_DEVICE_STATUS notifications (HID++ 2.0)**
```
Feature: 0x1D4B
Event: Sent when a device becomes active/inactive
Notification format:
  - data[1] == 1: Device requests reconfiguration (active)
  - data[2] == 1: Device powered on
Usage: Passive listening to react to status changes
```

### Activity detection walkthrough

When the user interacts with a device (keyboard/mouse):

```
1. The device sends a WIRELESS_DEVICE_STATUS notification (0x1D4B)
2. LogitechReceiver.NotificationListener captures it
3. The Device GenServer increments its activity counter
4. Registered callbacks receive {:device_active, device_id}
5. The application can react (context switch, notification, etc.)
```

## Usage examples

### 1. List receivers and paired devices

```elixir
alias LogitechReceiver.ReceiverManager

# Discover receivers
{:ok, receivers} = ReceiverManager.list_receivers()

# Each receiver contains:
# %LogitechReceiver.Receiver.Info{
#   path: "/dev/hidraw9",
#   name: "hidraw9",
#   receiver_type: :bolt,  # or :unifying
#   activity_counter: 0
# }

# List devices paired to a specific receiver
{:ok, devices} = ReceiverManager.list_paired_devices("/dev/hidraw9")

# Each device contains:
# %{
#   index: 1,
#   name: "MX Keys S",
#   device_type: :keyboard,
#   wpid: "B378"
# }
```

### 2. Listen for device activity

```elixir
alias LogitechReceiver.{ReceiverManager, Receiver}

# Discover receivers
{:ok, receivers} = ReceiverManager.list_receivers()

# Listen to a receiver's activity
receiver_path = "/dev/hidraw9"
Receiver.on_status_change(receiver_path, fn
  {:device_active, device_id} ->
    IO.puts("Device #{device_id} is active!")

  {:device_activity, device_id, counter} ->
    IO.puts("Device #{device_id} - Counter: #{counter}")
end)

# Keep the process alive
Process.sleep(:infinity)
```

## Configuration

In `config/config.exs`:

```elixir
config :logitech_receiver,
  scan_interval_ms: 5000,          # Re-scan receivers every 5 seconds
  debug_hid_packets: false,        # Log all HID packets for debugging
  max_receivers: 2
```

## Data structures

### Receiver info
```elixir
%LogitechReceiver.Receiver.Info{
  path: "/dev/hidraw9",
  name: "hidraw9",
  kind: :receiver,
  receiver_type: :bolt,  # :bolt or :unifying
  activity_counter: 0
}
```

### Paired device info
```elixir
%{
  index: 1,
  name: "MX Keys S",
  device_type: :keyboard,  # :keyboard, :mouse, :touchpad, etc.
  wpid: "B378"
}
```

### Events (callbacks)

Register callbacks to receive changes:

```elixir
Receiver.on_status_change(receiver_path, fn
  {:device_active, device_id} ->
    IO.puts("Device #{device_id} is active")

  {:device_activity, device_id, counter} ->
    IO.puts("Device #{device_id} activity counter: #{counter}")

  _ -> :ok
end)
```

## Comparison with Solaar (Python)

| Aspect | Solaar (Python) | LogitechReceiver (Elixir) |
|--------|---|---|
| Concurrency | Threads + GIL | GenServers (no contention) |
| Scalability | Limited by threads | Arbitrary number of receivers |
| HID I/O | Python hidapi binding | C NIF with POSIX raw I/O |
| Dependencies | Qt, pyudev, hidapi | elixir_make only |
| Type system | Dynamic | Type-safe with Dialyzer |
| Bolt support | ✅ | ✅ |
| Unifying support | ✅ | ✅ |

## HID++ resources

- [Solaar Project](https://github.com/pwr-Solaar/Solaar)
- [HID++ Protocol Documentation](https://github.com/cvuchener/hidpp)

## License

To be defined based on the original Solaar project (GPL-2.0).

## Implementation notes

### Key points

1. **Feature 0x1D4B (WIRELESS_DEVICE_STATUS)**: Notification when a device is active
2. **C NIF**: Needed because Erlang `:file` does not support raw HID I/O
3. **Elixir binaries**: Strings are UTF-8 binaries, not `char*`
4. **Registry**: Receivers are registered for lookup by path
5. **Bolt & Unifying**: Automatic detection via register 0x2FB probe

### Error handling

The system automatically handles:
- USB disconnects
- Communication timeouts (100ms in the NIF)
- Malformed data
- Invalid notifications

## Help & support

If you run into issues:

1. Check permissions on `/dev/hidraw*`
2. Ensure `erlang-dev` is installed to compile the NIF
3. Enable `debug_hid_packets` to inspect communications
4. Inspect Elixir logs for detailed errors

## Limitations

- Activity detection is limited to the current host (no multi-host tracking)
- Requires permissions to access `/dev/hidraw*` devices
- Linux/Unix only (POSIX I/O)
- Only monitors activity through receivers (no direct USB device support)

## Documentation for Hex.pm

- Generate API docs locally with `mix docs`; HexDocs will use this README as the landing page.
- Ensure module docs (`@moduledoc` and `@doc`) stay in sync with the public API before publishing.
