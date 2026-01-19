defmodule Mix.Tasks.Monitor do
  @moduledoc """
  Monitor all paired Logitech devices and display their online/offline status in real-time.

  ## Usage

      mix monitor

  The monitor will display a live table showing all discovered receivers and paired devices.
  Device status changes are updated in real-time.

   ## Controls

   - Press Ctrl+C: Exit the monitor

  """

  use Mix.Task
  alias LogitechReceiver.{ReceiverManager, Receiver, PairedDevice}

  @shortdoc "Monitor Logitech device status in real-time"

  defmodule State do
    defstruct devices: %{}, last_update: nil
  end

  @impl Mix.Task
  def run(_args) do
    # Start the application
    Mix.Task.run("app.start")

    # Set up cleanup handler for terminal restoration
    Process.flag(:trap_exit, true)

    # Give the application a moment to initialize
    Process.sleep(500)

    IO.puts(
      "\n" <> IO.ANSI.cyan() <> IO.ANSI.bright() <> "Logitech Device Monitor" <> IO.ANSI.reset()
    )

    IO.puts(IO.ANSI.cyan() <> String.duplicate("=", 80) <> IO.ANSI.reset())
    IO.puts("")

    # Discover devices and set up monitoring
    case discover_devices() do
      {:ok, devices} when devices == [] ->
        IO.puts(IO.ANSI.yellow() <> "No Logitech receivers or devices found." <> IO.ANSI.reset())
        IO.puts("Please ensure a Logitech Unifying or Bolt receiver is connected.\n")
        :ok

      {:ok, devices} ->
        IO.puts(
          IO.ANSI.green() <>
            "Found #{length(devices)} device(s). Starting monitor..." <> IO.ANSI.reset()
        )

        IO.puts("")

        # Register callbacks for each device
        monitor_pid = self()

        Enum.each(devices, fn {receiver_path, device_index, _info} ->
          register_callback(receiver_path, device_index, monitor_pid)
        end)

        # Wait briefly for initial pings to complete
        Process.sleep(1000)

        # Query actual device status and host info from PairedDevice GenServers
        devices_with_status =
          Enum.map(devices, fn {r, d, info} ->
            status =
              case PairedDevice.get_info(r, d) do
                {:ok, device_info} -> device_info.status
                _ -> :unknown
              end

            # Try to get host info for multi-host support (may not be supported on all devices)
            host_info =
              case PairedDevice.get_host_info(r, d) do
                {:ok, hi} -> hi
                # Device doesn't support host switching
                {:error, :not_supported} -> nil
                # Query failed, but device might support it later
                {:error, _} -> nil
              end

            # Enrich device info with receiver_path, device_index, actual status, and host info
            enriched_info =
              Map.merge(info, %{
                receiver_path: r,
                device_index: d,
                status: status,
                last_seen: DateTime.utc_now(),
                host_info: host_info
              })

            {r, d, enriched_info}
          end)

        # Initial display
        initial_state = %State{
          devices: Map.new(devices_with_status, fn {r, d, info} -> {{r, d}, info} end),
          last_update: DateTime.utc_now()
        }

        clear_screen()
        display_devices(initial_state.devices)
        display_footer(initial_state.last_update)

        # Start keyboard input listener
        start_input_listener(self())

        # Start monitoring loop
        monitor_loop(initial_state)

      {:error, reason} ->
        IO.puts(
          IO.ANSI.red() <> "Error discovering devices: #{inspect(reason)}" <> IO.ANSI.reset()
        )

        :ok
    end
  end

  defp discover_devices do
    case ReceiverManager.list_receivers() do
      {:ok, receivers} ->
        devices =
          receivers
          |> Enum.flat_map(fn receiver_info ->
            case Receiver.list_paired_devices(receiver_info.path) do
              {:ok, paired_devices} ->
                Enum.map(paired_devices, fn device ->
                  {receiver_info.path, device.index, device}
                end)

              {:error, _} ->
                []
            end
          end)

        {:ok, devices}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp register_callback(receiver_path, device_index, monitor_pid) do
    callback = fn msg ->
      send(monitor_pid, {:device_event, receiver_path, device_index, msg})
    end

    PairedDevice.on_status_change(receiver_path, device_index, callback)
  end

  defp start_input_listener(monitor_pid) do
    spawn_link(fn ->
      input_loop(monitor_pid)
    end)
  end

  defp input_loop(monitor_pid) do
    # Read a single character (this will block, but that's okay since it's in a separate process)
    case IO.read(1) do
      :eof ->
        :ok

      {:error, _reason} ->
        :ok

      data when is_binary(data) ->
        case String.to_charlist(data) do
          [3] ->
            # Ctrl+C - exit
            System.halt(0)

          _ ->
            # Ignore other input
            input_loop(monitor_pid)
        end
    end
  end

  defp monitor_loop(state) do
    receive do
      {:device_event, receiver_path, device_index, {:status_changed, _changed_index, new_status}} ->
        # Update device status
        key = {receiver_path, device_index}

        updated_devices =
          case Map.get(state.devices, key) do
            nil ->
              state.devices

            device_info ->
              updated_info = %{device_info | status: new_status, last_seen: DateTime.utc_now()}
              Map.put(state.devices, key, updated_info)
          end

        new_state = %{state | devices: updated_devices, last_update: DateTime.utc_now()}

        # Refresh display
        clear_screen()
        display_devices(new_state.devices)
        display_footer(new_state.last_update)

        monitor_loop(new_state)

      {:device_event, _receiver_path, _device_index, _other_msg} ->
        # Ignore other messages for now
        monitor_loop(state)

      :refresh ->
        # Manual refresh - just redisplay
        new_state = %{state | last_update: DateTime.utc_now()}
        clear_screen()
        display_devices(new_state.devices)
        display_footer(new_state.last_update)
        monitor_loop(new_state)
    after
      2000 ->
        # Periodic refresh every second
        send(self(), :refresh)
        monitor_loop(state)
    end
  end

  defp clear_screen do
    IO.write(IO.ANSI.clear())
    IO.write(IO.ANSI.home())
  end

  defp display_devices(devices) do
    IO.puts(IO.ANSI.cyan() <> IO.ANSI.bright() <> "Logitech Device Monitor" <> IO.ANSI.reset())
    IO.puts(IO.ANSI.cyan() <> String.duplicate("=", 80) <> IO.ANSI.reset())
    IO.puts("")

    if map_size(devices) == 0 do
      IO.puts(IO.ANSI.yellow() <> "No devices found." <> IO.ANSI.reset())
    else
      # Print header
      IO.puts(format_header())
      IO.puts(IO.ANSI.cyan() <> String.duplicate("-", 80) <> IO.ANSI.reset())

      # Print each device
      devices
      |> Enum.sort_by(fn {{receiver_path, device_index}, _info} ->
        {receiver_path, device_index}
      end)
      |> Enum.each(fn {{_receiver_path, _device_index}, info} ->
        IO.puts(format_device(info))
      end)

      IO.puts("")
    end
  end

  defp format_header do
    receiver = String.pad_trailing("Receiver", 20)
    index = String.pad_trailing("Idx", 4)
    name = String.pad_trailing("Device Name", 25)
    type = String.pad_trailing("Type", 12)
    status = "Status"

    IO.ANSI.bright() <>
      "#{receiver} #{index} #{name} #{type} #{status}" <> IO.ANSI.reset()
  end

  defp format_device(info) do
    receiver = info.receiver_path |> Path.basename() |> String.pad_trailing(20)
    index = info.device_index |> to_string() |> String.pad_trailing(4)
    name = String.pad_trailing(info.name || "Unknown", 25)
    type = format_device_type(info.device_type) |> String.pad_trailing(12)
    status = format_status(info.status)

    "#{receiver} #{index} #{name} #{type} #{status}"
  end

  defp format_device_type(type) do
    case type do
      :keyboard -> "Keyboard"
      :mouse -> "Mouse"
      :numpad -> "Numpad"
      :presenter -> "Presenter"
      :trackball -> "Trackball"
      :touchpad -> "Touchpad"
      :tablet -> "Tablet"
      _ -> "Unknown"
    end
  end

  defp format_status(status) do
    case status do
      :online ->
        IO.ANSI.green() <> IO.ANSI.bright() <> "● ONLINE" <> IO.ANSI.reset()

      :offline ->
        IO.ANSI.red() <> "○ OFFLINE" <> IO.ANSI.reset()

      :unknown ->
        IO.ANSI.yellow() <> "? UNKNOWN" <> IO.ANSI.reset()

      _ ->
        IO.ANSI.yellow() <> "? #{status}" <> IO.ANSI.reset()
    end
  end

  defp display_footer(datetime) do
    time_str = datetime |> DateTime.to_time() |> Time.to_string() |> String.slice(0..7)
    footer_text = "Last update: #{time_str} | Press Ctrl+C to exit"
    IO.puts(IO.ANSI.faint() <> footer_text <> IO.ANSI.reset())
  end
end
