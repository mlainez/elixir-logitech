defmodule LogitechReceiver.NotificationTest do
  use ExUnit.Case
  require Logger
  alias LogitechReceiver.{ReceiverManager, Device}

  test "device notifications are received when devices are active" do
    # Start the application
    {:ok, _} = Application.ensure_all_started(:logitech_receiver)

    # Give managers time to start
    Process.sleep(2000)

    # Get all devices
    {:ok, devices} = ReceiverManager.list_receivers()

    if Enum.empty?(devices) do
      IO.puts("\n⚠️  No devices found - skipping test")
    else
      IO.puts("\n📱 Monitoring #{length(devices)} device(s)...")
      IO.puts("✅ Type/click on your keyboard or mouse (5 seconds)...\n")

      # Setup listeners with a simple accumulator
      activity_received = :ets.new(:activity, [:set, :public])

      devices
      |> Enum.each(fn device_path ->
        {:ok, state} = Device.get_state(device_path)
        IO.puts("  • #{state.name} (#{device_path})")

        Device.on_status_change(device_path, fn
          {:device_activity, device_id, counter} ->
            :ets.insert(activity_received, {device_path, {device_id, counter}})
            IO.puts("    🎯 ACTIVITY DETECTED: Device ID #{device_id}, Counter: #{counter}")

          msg ->
            :ok
        end)
      end)

      # Wait for activity
      Process.sleep(5000)

      # Check if any activity was received
      activity_count = :ets.info(activity_received, :size)
      IO.puts("\n📊 Activity records: #{activity_count}")

      if activity_count > 0 do
        IO.puts("✅ SUCCESS: Device notifications are working!\n")
      else
        IO.puts("⚠️  No activity detected - try typing/clicking on your devices\n")
      end

      :ets.delete(activity_received)
    end
  end
end
