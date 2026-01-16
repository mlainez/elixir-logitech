# LogitechReceiver - Elixir Implementation

Elixir implementation to detect Logitech device activity on Unifying wireless receivers.

## About

This project provides a system to monitor Logitech peripherals connected through a receiver, with support for:

- ✅ **Activity detection**: Quickly identify which device is active
- ✅ **Real-time notifications**: Listen for device status changes
- ✅ **Multi-device**: Handle multiple receivers in parallel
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
├── device.ex                   # Device GenServer
├── device_manager.ex           # Device lifecycle management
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
Benefit: Event-driven, automatic detection without polling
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

## C NIF implementation

The module uses a C NIF for HID raw I/O. Erlang `:file` cannot open character devices with the synchronous flags needed, so POSIX `open()`, `write()`, and `read()` with `O_SYNC` are used directly.

```c
// c_src/hid_nif.c
int fd = open(device_path, O_RDWR | O_SYNC, 0);
write(fd, request.data, request.size);
select(fd + 1, &readfds, NULL, NULL, &tv);  // 100ms timeout
ssize_t n = read(fd, response, HID_BUFFER_SIZE);
close(fd);
```

**Important**: Elixir strings are UTF-8 binaries, not C char lists. The NIF uses `enif_inspect_binary()` to extract binary data.

## Usage examples

### 1. Listen for device activity

```elixir
alias LogitechReceiver.{ReceiverManager, Device}

# Discover devices
{:ok, devices} = ReceiverManager.list_receivers()

# Listen to a device's activity
device_path = "/dev/hidraw9"
Device.on_status_change(device_path, fn
  {:device_active, device_id} ->
    IO.puts("Device #{device_id} is active!")

  {:device_activity, device_id, counter} ->
    IO.puts("Device #{device_id} - Counter: #{counter}")
end)

# Keep the process alive
Process.sleep(:infinity)
```

### 2. Test script

See `examples/test_device_activity.exs` for a complete example:

```bash
mix run examples/test_device_activity.exs
```

## Installation

### System dependencies

The C NIF requires Erlang headers to compile:

```bash
# Linux (Debian/Ubuntu)
sudo apt-get install erlang-dev

# Arch Linux
sudo pacman -S erlang

# macOS
brew install erlang

# Erlang headers are automatically discovered by the Makefile
```

### Elixir setup

1. Add to `mix.exs`:
```elixir

  [
    {:elixir_make, "~> 0.8", runtime: false}
  ]
end

def project do
  [
    # ...
    compilers: [:elixir_make] ++ Mix.compilers(),
    # ...
  ]
end
```

2. Compile:
```bash
mix deps.get
mix compile
```

The Makefile automatically builds the C NIF as `priv/hid_nif.so`.

## Configuration

In `config/config.exs`:

```elixir
config :logitech_receiver,
  device_discovery_interval: 5000,  # Re-scan devices every 5 seconds
  debug_hid_packets: false,         # Log all HID packets for debugging
  max_devices: 32
```

## Data structures

### Device state
```elixir
%{
  path: "/dev/hidraw0",
  device_number: 1,
  name: "Wireless Keyboard K480",
  kind: :keyboard,
  activity_counter: 42,
  callbacks: [...],
  listener_pid: #PID<0.123.0>
}
```

### Events (callbacks)

Register callbacks to receive changes:

```elixir
Device.on_status_change(device_path, fn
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
| Scalability | Limited by number of threads | Arbitrary number of devices |
| HID I/O | Python hidapi binding | C NIF with POSIX raw I/O |
| Dependencies | Qt, pyudev, hidapi | elixir_make only |
| Type system | Dynamic | Type-safe with Dialyzer |

## HID++ resources

- [Solaar Project](https://github.com/pwr-Solaar/Solaar)
- [HID++ Protocol Documentation](https://github.com/cvuchener/hidpp)

## License

To be defined based on the original Solaar project (GPL-2.0).

## Implementation notes

### Key points

1. **Feature 0x1D4B (WIRELESS_DEVICE_STATUS)**: Notification when the device is active
2. **C NIF**: Needed because Erlang `:file` does not support raw HID I/O
3. **Elixir binaries**: Strings are UTF-8 binaries, not `char*`
4. **Registry**: Devices are registered for lookup by path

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
- Requires permissions to access hidraw devices
- Linux/Unix only (POSIX I/O)

## Documentation for Hex.pm

- Generate API docs locally with `mix docs`; HexDocs will use this README as the landing page.
- Ensure module docs (`@moduledoc` and `@doc`) stay in sync with the public API before publishing.
