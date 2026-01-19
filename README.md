# LogitechReceiver - Elixir Implementation

![Vibe Code](https://img.shields.io/badge/Status-Vibe%20Code-red)

Elixir implementation for managing Logitech devices on Unifying and Bolt wireless receivers.

## About

This project provides a comprehensive system to monitor and control Logitech peripherals connected through wireless receivers, with support for:

- ✅ **Device online/offline detection**: Real-time status monitoring with reliable ping-based detection
- ✅ **Host switching (Easy Switch)**: Programmatically change device channels
- ✅ **Activity notifications**: Listen for device status changes and activity
- ✅ **Multi-receiver support**: Handle multiple receivers in parallel
- ✅ **Bolt & Unifying**: Automatic detection and support for both receiver types
- ✅ **Concurrent architecture**: GenServer-based design for optimal performance
- ✅ **Native HID I/O**: C NIF with POSIX raw I/O for maximum throughput
- ✅ **Type-safe**: Full type specifications with Dialyzer validation

## Features

### Device Management

- **Device Enumeration**: Automatic discovery of receivers and paired devices
- **Online/Offline Tracking**: Continuous ping-based monitoring (500ms intervals)
- **Device Information**: Name, type (keyboard/mouse), WPID, connection status
- **Receiver Filtering**: Smart filtering of duplicate USB interfaces and child devices

### Host Switching (Easy Switch)

Control which computer/host a device is connected to:

```elixir
alias LogitechReceiver.PairedDevice

# Check host information
{:ok, info} = PairedDevice.get_host_info("/dev/hidraw5", 1)
# => %{num_hosts: 3, current_host: 1}

# Change to host 0
:ok = PairedDevice.change_host("/dev/hidraw5", 1, 0)
# Device immediately switches to host 0
```

### Real-time Status Monitoring

Monitor device status changes with callbacks:

```elixir
PairedDevice.on_status_change("/dev/hidraw0", 1, fn msg ->
  case msg do
    {:status_changed, device_idx, :online} ->
      IO.puts("Device #{device_idx} came online")

    {:status_changed, device_idx, :offline} ->
      IO.puts("Device #{device_idx} went offline")
  end
end)
```

## Architecture

### Main Modules

```
LogitechReceiver/
├── application.ex              # Application entrypoint
├── receiver_manager.ex         # Manages receiver lifecycle
├── receiver.ex                 # GenServer per receiver
├── paired_device.ex            # GenServer per paired device
├── hid.ex                      # Low-level HID I/O via C NIF
├── hidpp.ex                    # HID++ protocol constants
└── config.ex                   # Configuration helpers

c_src/
└── hid_nif.c                   # NIF for POSIX raw HID I/O
```

### Key Design Decisions

1. **One GenServer per device**: Each paired device has its own process for independent monitoring
2. **Ping-based status**: Active ping every 500ms to reliably detect online/offline (avoids false positives from lingering notifications)
3. **Persistent NIF handles**: HID devices kept open for faster I/O
4. **Notification forwarding**: During ping operations, non-matching messages are forwarded to prevent data loss
5. **Retry logic**: 3 retries for transient errors (EPIPE, etc.)

## HID++ Protocol

### Supported Features

#### **Device Ping (0x0000 - ROOT)**
```
Purpose: Check device responsiveness
Function: 0x00 (Get Feature)
Usage: Continuous polling to detect online/offline status
```

#### **Device Name (0x0005)**
```
Purpose: Get device name string
Function: 0x00 (Read name length and content)
Usage: Device enumeration
```

#### **Change Host (0x1814)**
```
Purpose: Switch Easy Switch channel
Function: 0x00 (Get host info) - Returns num_hosts, current_host
Function: 0x01 (Set host) - Change to specified host index
Usage: Programmatic host switching
Important: no_reply=true (device switches immediately)
```

#### **Hosts Info (0x1815)**
```
Purpose: Get detailed host information
Function: 0x00 (Get host info)
Function: 0x10 (Get host details)
Function: 0x30 (Get host name)
Usage: Query host names and status
```

#### **Wireless Device Status (0x1D4B)**
```
Purpose: Notification when device becomes active/inactive
Event: Sent on device activity
Notification format:
  - data[1] == 1: Device requests reconfiguration
  - data[2] == 1: Device powered on
Usage: Activity detection
```

### Status Detection Strategy

The system uses a **ping-based approach** (not notification-based) for reliable status:

```
Every 500ms:
1. Clear input buffer (while preserving relevant HID++ notifications)
2. Send minimal ping (ROOT feature query with random marker)
3. Read responses in loop until matching ping found
   - Forward non-matching messages to notification callback
   - Match on marker byte to identify correct response
4. Update status: online if ping succeeds, offline after 2+ failures
```

**Why ping-based?**
- Notifications can linger briefly after Easy Switch channel change
- Direct pings provide immediate, accurate status
- Matches Solaar's `ping()` implementation (base.py:617-671)

## Usage Examples

### 1. List Receivers and Devices

```elixir
alias LogitechReceiver.ReceiverManager

# Get receiver manager state
receiver_manager = Process.whereis(LogitechReceiver.ReceiverManager)
state = :sys.get_state(receiver_manager)

# Iterate receivers
for {path, receiver_pid} <- state.receivers do
  receiver_state = :sys.get_state(receiver_pid)

  IO.puts("Receiver: #{path} (#{receiver_state.receiver_type})")

  # List paired devices
  for {device_idx, device_pid} <- receiver_state.paired_devices do
    device_state = :sys.get_state(device_pid)
    IO.puts("  [#{device_idx}] #{device_state.name} - #{device_state.status}")
  end
end
```

### 2. Monitor Device Status

```elixir
alias LogitechReceiver.PairedDevice

# Register callback for status changes
PairedDevice.on_status_change("/dev/hidraw0", 1, fn msg ->
  case msg do
    {:status_changed, idx, status} ->
      IO.puts("Device #{idx} is now #{status}")
  end
end)

# Get current device info
{:ok, info} = PairedDevice.get_info("/dev/hidraw0", 1)
IO.puts("Device: #{info.name}, Status: #{info.status}")
```

### 3. Change Device Host (Easy Switch)

```elixir
alias LogitechReceiver.PairedDevice

# Check current host
case PairedDevice.get_host_info("/dev/hidraw5", 1) do
  {:ok, %{num_hosts: num, current_host: current}} ->
    IO.puts("Device has #{num} hosts, currently on #{current}")

    # Switch to host 0
    case PairedDevice.change_host("/dev/hidraw5", 1, 0) do
      :ok ->
        IO.puts("Device switching to host 0...")
        # Device will go offline and connect to host 0

      {:error, :not_supported} ->
        IO.puts("Device doesn't support host switching")
    end

  {:error, :not_supported} ->
    IO.puts("Device doesn't support Easy Switch")
end
```

### 4. Running the Application

Start the application to begin monitoring devices:

```bash
# Start in interactive mode
iex -S mix

# The application will automatically discover receivers and paired devices
# Check device status programmatically as shown in the examples above
```

### 5. Real-time Monitor

Use the built-in monitor task to view all devices in real-time:

```bash
mix monitor
```

This will display a live table showing:
- All connected receivers and their paths
- Paired devices with their names, types, and connection status
- Real-time status updates (online/offline changes)
- Last update timestamp

The monitor refreshes automatically and shows status changes as they happen. Press `Ctrl+C` to exit.

## Configuration

In `config/config.exs`:

```elixir
config :logitech_receiver,
  debug_hid_packets: false        # Log all HID packets for debugging

config :logger,
  level: :info                    # Change to :debug for more detailed logs
```

**Note:** The receiver manager uses a 5-second scan interval by default to discover new receivers.

## API Reference

### LogitechReceiver.PairedDevice

**Device Information:**
```elixir
# Get device info
{:ok, info} = PairedDevice.get_info(receiver_path, device_index)
# => %DeviceInfo{name: "MX KEYS S", status: :online, ...}
```

**Status Monitoring:**
```elixir
# Mark device as active (called by notification system)
PairedDevice.mark_active(receiver_path, device_index)

# Force a ping check
PairedDevice.ping(receiver_path, device_index)

# Register status change callback
PairedDevice.on_status_change(receiver_path, device_index, callback_fn)
```

**Host Switching:**
```elixir
# Get host information
{:ok, info} = PairedDevice.get_host_info(receiver_path, device_index)
# => %{num_hosts: 3, current_host: 1}

# Change host (0-based index)
:ok = PairedDevice.change_host(receiver_path, device_index, 0)
```

### Return Types

```elixir
# Host info
{:ok, %{num_hosts: integer(), current_host: integer()}}
{:error, :not_supported}

# Host change
:ok
{:error, :not_supported | {:hidpp_error, integer()} | String.t()}

# Device info
{:ok, %DeviceInfo{}}
{:error, reason}
```

## Key Implementation Details

### Device Filtering

The system applies smart filtering to avoid duplicate devices:

1. **Logitech-only**: Filters by vendor ID 0x046D
2. **USB interface selection**: For multi-interface devices, selects interface 1.2 (HID++ protocol)
3. **Child device filtering**: Unifying receivers create child hidraw nodes for each device - these are filtered out
4. **Result**: Each physical receiver appears only once

### Ping Implementation

Based on Solaar's `ping()` (base.py:617-671):

```python
# Solaar approach
1. Clear input buffer (preserve relevant messages)
2. Send ping with random marker
3. Loop read until:
   - Find matching response (marker matches)
   - Timeout (device offline)
   - Forward non-matching to notification handler
```

**Critical fixes applied:**
- Buffer clearing preserves HID++ messages (0x10, 0x11, 0x20, 0x21)
- Loop-based reading prevents missing ping response behind movement reports
- Movement reports forwarded to notification system (not dropped)

### Host Change Protocol

**HID++ 2.0 Implementation:**
```
1. Query feature index for CHANGE_HOST (0x1814) using ROOT feature
2. Read current host: function 0x00 → [num_hosts, current_host]
3. Write new host: function 0x01 with parameter [host_index]
   - CRITICAL: no_reply=true (device switches immediately)
4. Device disconnects from current host and connects to target host
```

**Byte-level format:**
```
[report_id, device_id, feature_idx, func_sw, host_idx, padding...]

Example to switch to host 0:
[0x10, 0x01, 0x09, 0x13, 0x00, 0x00, 0x00]
  │     │     │     │     │
  │     │     │     │     └─ Host index (0)
  │     │     │     └─ Function(1) << 4 | sw_id(3) = 0x13
  │     │     └─ Feature index for CHANGE_HOST
  │     └─ Device ID
  └─ Short message report ID
```

### Bolt vs Unifying Differences

| Feature | Unifying | Bolt |
|---------|----------|------|
| Register reads | 0x00 param | 0x01 param |
| Device name format | Short (0x10) | Long (0x11) |
| Name register | 0x2B5 sub 0x40 | 0x2B5 sub 0x60 |
| Child devices | Yes (filtered) | No |
| USB interface | 1.2 (selected) | 1.2 (selected) |
| HID++ features | Same | Same |

## Comparison with Solaar (Python)

| Aspect | Solaar (Python) | LogitechReceiver (Elixir) |
|--------|---|---|
| Concurrency | Threads + GIL | GenServers (no contention) |
| Scalability | Limited by threads | Arbitrary number of devices |
| HID I/O | Python hidapi binding | C NIF with POSIX raw I/O |
| Status detection | Notification-based | Ping-based (more reliable) |
| Host switching | ✅ Full support | ✅ Full support |
| Device filtering | Manual checks | Automatic (sysfs-based) |
| Type safety | Dynamic | Static with Dialyzer |
| Dependencies | Qt, pyudev, hidapi | elixir_make only |
| Bolt support | ✅ | ✅ |
| Unifying support | ✅ | ✅ |

## Testing

### Type Safety

```bash
# Compile with all warnings
mix compile --all-warnings --warnings-as-errors

# Run Dialyzer
mix dialyzer
```

### Manual Testing

You can test the functionality by starting an interactive session:

```bash
iex -S mix

# List all receivers
{:ok, receivers} = LogitechReceiver.ReceiverManager.list_receivers()

# Get device info
{:ok, info} = LogitechReceiver.PairedDevice.get_info("/dev/hidraw0", 1)

# Test host switching
{:ok, host_info} = LogitechReceiver.PairedDevice.get_host_info("/dev/hidraw0", 1)
:ok = LogitechReceiver.PairedDevice.change_host("/dev/hidraw0", 1, 0)
```

## Troubleshooting

### Device appears offline

1. Check if device is on correct Easy Switch channel
2. Try manually using Easy Switch button
3. Check ping interval (default 500ms may be too frequent for some devices)
4. Enable debug logging: `Logger.configure(level: :debug)`

### Permission denied on /dev/hidraw*

```bash
# Add user to input group
sudo usermod -a -G input $USER

# Or use udev rules (recommended)
sudo tee /etc/udev/rules.d/99-logitech.rules <<EOF
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="046d", MODE="0666"
EOF

sudo udevadm control --reload-rules
sudo udevadm trigger
```

### Host change doesn't work

1. Verify device supports Easy Switch: `PairedDevice.get_host_info/2`
2. Check device has multiple host slots configured
3. Ensure no_reply option is used (automatic in implementation)
4. Device must be online before sending command

## HID++ Resources

- [Solaar Project](https://github.com/pwr-Solaar/Solaar) - Reference implementation
- [HID++ Protocol Documentation](https://github.com/cvuchener/hidpp)
- [Logitech HID++ Specification](https://lekensteyn.nl/logitech-unifying.html)

## Installation

Add to your `mix.exs`:

```elixir
def deps do
  [
    {:logitech_receiver, "~> 0.1.0"}
  ]
end
```

### Build Requirements

- Erlang/OTP 24+
- Elixir 1.14+
- GCC (for compiling NIF)
- Linux with hidraw support

```bash
# Install dependencies
mix deps.get

# Compile (includes C NIF)
mix compile
```

## License

To be defined based on the original Solaar project (GPL-2.0).

## Acknowledgments

This implementation is heavily inspired by [Solaar](https://github.com/pwr-Solaar/Solaar), the excellent Linux device manager for Logitech devices. Many protocol details and approaches are based on Solaar's well-documented codebase.

## Contributing

Contributions welcome! Areas of interest:

- Battery status monitoring (HID++ features 0x1000, 0x1004)
- DPI adjustment (gaming mice)
- Button remapping
- Firmware version detection
- Additional device features

## Limitations

- Linux/Unix only (POSIX I/O)
- Requires permissions to access `/dev/hidraw*` devices
- Only monitors devices through receivers (no direct USB/Bluetooth support)
- Some features may not work on older devices (HID++ 1.0 only)
