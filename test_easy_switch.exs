#!/usr/bin/env elixir

defmodule EasySwitchMonitor do
  def run do
    IO.puts("=== Easy Switch Status Monitor ===")
    IO.puts("This will monitor both devices for Easy Switch status changes.")
    IO.puts("")

    # Start the application
    LogitechReceiver.Application.start(:normal, [])
    IO.puts("Application started, waiting for enumeration...")
    Process.sleep(3000)

    receiver_manager = Process.whereis(LogitechReceiver.ReceiverManager)

    if !receiver_manager do
      IO.puts("❌ ReceiverManager not found!")
      System.halt(1)
    end

    # Get all receivers and their devices
    state = :sys.get_state(receiver_manager)
    receivers = state.receivers

    if map_size(receivers) == 0 do
      IO.puts("❌ No receivers found!")
      System.halt(1)
    end

    IO.puts("Found #{map_size(receivers)} receiver(s):")
    IO.puts("")

    # Collect all device PIDs with their info
    initial_devices = collect_devices(receivers)

    if Enum.empty?(initial_devices) do
      IO.puts("❌ No devices found!")
      System.halt(1)
    end

    IO.puts("")
    IO.puts("═══════════════════════════════════════════════════════")
    IO.puts("Monitoring device status changes...")
    IO.puts("═══════════════════════════════════════════════════════")
    IO.puts("")
    IO.puts("Instructions:")
    IO.puts("1. Use Easy Switch button on your device to switch channels")
    IO.puts("2. Watch the status changes below")
    IO.puts("3. Press Ctrl+C to stop")
    IO.puts("")
    IO.puts("Expected behavior:")
    IO.puts("  - Device should go OFFLINE when switched away")
    IO.puts("  - Device should come back ONLINE when switched back")
    IO.puts("")

    # Print header
    IO.puts(
      String.pad_trailing("Time", 12) <>
        " | " <>
        String.pad_trailing("Device", 25) <>
        " | " <>
        String.pad_trailing("Receiver", 15) <>
        " | " <>
        "Status"
    )

    IO.puts(String.duplicate("─", 80))

    # Start monitoring loop
    monitor_devices(initial_devices)
  end

  defp collect_devices(receivers) do
    Enum.reduce(receivers, [], fn {path, receiver_pid}, acc ->
      if Process.alive?(receiver_pid) do
        try do
          receiver_state = :sys.get_state(receiver_pid, 5000)
          paired_devices = receiver_state.paired_devices

          devices =
            Enum.reduce(paired_devices, [], fn {device_idx, device_pid}, device_acc ->
              if Process.alive?(device_pid) do
                try do
                  device_state = :sys.get_state(device_pid, 5000)

                  device_info = %{
                    name: device_state.name,
                    index: device_idx,
                    pid: device_pid,
                    receiver_path: path,
                    status: device_state.status
                  }

                  IO.puts("  [#{device_idx}] #{device_state.name} on #{path}")
                  IO.puts("      Status: #{device_state.status}")
                  IO.puts("      PID: #{inspect(device_pid)}")
                  IO.puts("")

                  [device_info | device_acc]
                catch
                  :exit, _ -> device_acc
                end
              else
                device_acc
              end
            end)

          devices ++ acc
        catch
          :exit, _ -> acc
        end
      else
        acc
      end
    end)
  end

  defp monitor_devices(devices) do
    # Poll device states
    updated_devices =
      Enum.map(devices, fn device ->
        if Process.alive?(device.pid) do
          try do
            current_state = :sys.get_state(device.pid, 1000)

            if current_state.status != device.status do
              # Status changed!
              timestamp = DateTime.utc_now() |> DateTime.to_time() |> Time.to_string()
              # HH:MM:SS.mm
              timestamp = timestamp |> String.slice(0..10)

              status_str =
                case current_state.status do
                  :online -> IO.ANSI.green() <> "ONLINE" <> IO.ANSI.reset()
                  :offline -> IO.ANSI.red() <> "OFFLINE" <> IO.ANSI.reset()
                  other -> to_string(other)
                end

              receiver_short = device.receiver_path |> Path.basename()

              IO.puts(
                String.pad_trailing(timestamp, 12) <>
                  " | " <>
                  String.pad_trailing(device.name, 25) <>
                  " | " <>
                  String.pad_trailing(receiver_short, 15) <>
                  " | " <>
                  status_str
              )

              # Update our tracking
              %{device | status: current_state.status}
            else
              device
            end
          catch
            :exit, _ -> device
          end
        else
          device
        end
      end)

    # Sleep a bit before next poll
    Process.sleep(500)

    # Continue monitoring
    monitor_devices(updated_devices)
  end
end

# Run the monitor
EasySwitchMonitor.run()
