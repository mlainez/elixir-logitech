defmodule LogitechReceiver.PairedDevice do
  @moduledoc """
  Manages a single paired device on a Logitech receiver.

  Each paired device has its own GenServer that:
  - Maintains online/offline status
  - Periodically pings the device to check connectivity
  - Detects when a device becomes active or inactive
  - Provides battery level information when available
  """

  use GenServer
  require Logger
  import Bitwise
  alias LogitechReceiver.HID

  # Check status every 500ms - fast enough for responsiveness
  @ping_interval_ms 300

  defmodule DeviceInfo do
    @moduledoc """
    Public information about a paired device.
    """
    defstruct [
      :receiver_path,
      :device_index,
      :wpid,
      :device_type,
      :name,
      :status,
      :last_seen
    ]
  end

  defmodule State do
    defstruct [
      :receiver_path,
      :device_index,
      :wpid,
      :device_type,
      :name,
      # :online | :offline | :unknown
      :status,
      # Last time we received a response
      :last_seen,
      # Last time we sent a ping
      :last_ping,
      :ping_timer_ref,
      :callbacks,
      # Count of consecutive failed pings
      consecutive_ping_failures: 0
    ]
  end

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(opts) do
    receiver_path = opts[:receiver_path]
    device_index = opts[:device_index]

    name =
      {:via, Registry,
       {LogitechReceiver.Registry, "paired_device:#{receiver_path}:#{device_index}"}}

    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def stop(receiver_path, device_index) do
    GenServer.stop(via_tuple(receiver_path, device_index))
  end

  @doc """
  Get the current device information.
  """
  def get_info(receiver_path, device_index) do
    GenServer.call(via_tuple(receiver_path, device_index), :get_info, 5000)
  end

  @doc """
  Mark device as active (called when we receive notifications from it).
  """
  def mark_active(receiver_path, device_index) do
    GenServer.cast(via_tuple(receiver_path, device_index), :mark_active)
  end

  @doc """
  Force a ping to check device status.
  """
  def ping(receiver_path, device_index) do
    GenServer.cast(via_tuple(receiver_path, device_index), :ping_now)
  end

  @doc """
  Register a callback for status changes.

  Callback receives messages like:
  {:status_changed, device_index, :online | :offline}
  {:battery_updated, device_index, %{level: 0-100, status: :charging | :discharging | :full}}
  """
  def on_status_change(receiver_path, device_index, callback_fun) do
    GenServer.cast(via_tuple(receiver_path, device_index), {:register_callback, callback_fun})
  end

  @doc """
  Get host information from device (Easy Switch).

  Returns {:ok, host_info} where host_info contains:
  - num_hosts: Total number of host slots supported (typically 3)
  - current_host: Current active host index (0-based)

  Returns {:error, :not_supported} if device doesn't support host switching.
  """
  def get_host_info(receiver_path, device_index) do
    GenServer.call(via_tuple(receiver_path, device_index), :get_host_info, 5000)
  end

  @doc """
  Change the active host (Easy Switch channel).

  Parameters:
  - receiver_path: Path to the receiver device (e.g., "/dev/hidraw0")
  - device_index: Device index (1-6)
  - host_index: Target host index (0-based, typically 0-2)

  IMPORTANT: The device will immediately switch connection to the target host.
  After calling this function, the device will disconnect from the current host
  and connect to the specified host. You will see the device go offline if
  switching to a different host.

  Returns:
  - :ok if command was sent successfully
  - {:error, :not_supported} if device doesn't support host switching
  - {:error, reason} for other errors
  """
  def change_host(receiver_path, device_index, host_index) do
    GenServer.call(via_tuple(receiver_path, device_index), {:change_host, host_index}, 5000)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    receiver_path = opts[:receiver_path]
    device_index = opts[:device_index]
    wpid = opts[:wpid]
    device_type = opts[:device_type]
    name = opts[:name]

    Logger.info(
      "Starting paired device manager: #{name} (device #{device_index}) on #{receiver_path}"
    )

    state = %State{
      receiver_path: receiver_path,
      device_index: device_index,
      wpid: wpid,
      device_type: device_type,
      name: name,
      status: :unknown,
      last_seen: nil,
      last_ping: nil,
      ping_timer_ref: nil,
      callbacks: [],
      consecutive_ping_failures: 0
    }

    # Schedule first ping
    send(self(), :ping)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_info, _from, state) do
    info = %DeviceInfo{
      receiver_path: state.receiver_path,
      device_index: state.device_index,
      wpid: state.wpid,
      device_type: state.device_type,
      name: state.name,
      status: state.status,
      last_seen: state.last_seen
    }

    {:reply, {:ok, info}, state}
  end

  @impl true
  def handle_call(:get_host_info, _from, state) do
    alias LogitechReceiver.HIDpp

    # First, get the feature index for CHANGE_HOST (0x1814)
    case HID.get_feature_index(
           state.receiver_path,
           state.device_index,
           HIDpp.feature_change_host()
         ) do
      {:ok, feature_index} ->
        # Feature is supported, query host info using function 0x00
        case HID.read_hidpp20_index(
               state.receiver_path,
               state.device_index,
               feature_index,
               0x00
             ) do
          {:ok, <<num_hosts::8, current_host::8, _rest::binary>>} ->
            host_info = %{
              num_hosts: num_hosts,
              current_host: current_host
            }

            Logger.debug(
              "Device #{state.device_index} (#{state.name}): #{num_hosts} hosts, current host: #{current_host}"
            )

            {:reply, {:ok, host_info}, state}

          {:error, reason} = error ->
            Logger.warning(
              "Failed to read host info for device #{state.device_index}: #{inspect(reason)}"
            )

            {:reply, error, state}
        end

      {:error, :not_supported} = error ->
        Logger.debug(
          "Device #{state.device_index} (#{state.name}) does not support host switching"
        )

        {:reply, error, state}

      {:error, reason} = error ->
        Logger.warning(
          "Failed to query CHANGE_HOST feature for device #{state.device_index}: #{inspect(reason)}"
        )

        {:reply, error, state}
    end
  end

  @impl true
  def handle_call({:change_host, host_index}, _from, state) do
    alias LogitechReceiver.HIDpp

    Logger.info(
      "Changing host for device #{state.device_index} (#{state.name}) to host #{host_index}"
    )

    # First, get the feature index for CHANGE_HOST (0x1814)
    case HID.get_feature_index(
           state.receiver_path,
           state.device_index,
           HIDpp.feature_change_host()
         ) do
      {:ok, feature_index} ->
        # Feature is supported, send change host command using function 0x01
        # In HID++ 2.0, function IDs are 4 bits (0-15), so function 1 is the write/set function
        # IMPORTANT: no_reply must be true because device switches immediately
        case HID.write_hidpp20_index(
               state.receiver_path,
               state.device_index,
               feature_index,
               0x01,
               <<host_index>>,
               no_reply: true
             ) do
          :ok ->
            Logger.info(
              "Host change command sent successfully for device #{state.device_index} to host #{host_index}"
            )

            {:reply, :ok, state}

          {:error, reason} = error ->
            Logger.warning(
              "Failed to change host for device #{state.device_index}: #{inspect(reason)}"
            )

            {:reply, error, state}
        end

      {:error, :not_supported} = error ->
        Logger.debug(
          "Device #{state.device_index} (#{state.name}) does not support host switching"
        )

        {:reply, error, state}

      {:error, reason} = error ->
        Logger.warning(
          "Failed to query CHANGE_HOST feature for device #{state.device_index}: #{inspect(reason)}"
        )

        {:reply, error, state}
    end
  end

  @impl true
  def handle_cast(:mark_active, state) do
    now = System.system_time(:millisecond)

    # Notifications update last_seen but DON'T change status
    # Status is determined ONLY by pings to avoid oscillations
    # when device easy-switches (notifications still arrive briefly, but pings fail)
    new_state = %{state | last_seen: now}

    {:noreply, new_state}
  end

  def handle_cast(:ping_now, state) do
    send(self(), :ping)
    {:noreply, state}
  end

  def handle_cast({:register_callback, callback}, state) do
    {:noreply, %{state | callbacks: [callback | state.callbacks]}}
  end

  @impl true
  def handle_info(:ping, state) do
    # Cancel existing timer if any
    if state.ping_timer_ref do
      Process.cancel_timer(state.ping_timer_ref)
    end

    # Try to ping the device
    new_state = perform_ping(state)

    # Schedule next ping
    timer_ref = Process.send_after(self(), :ping, @ping_interval_ms)

    {:noreply, %{new_state | ping_timer_ref: timer_ref}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.ping_timer_ref do
      Process.cancel_timer(state.ping_timer_ref)
    end

    :ok
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp via_tuple(receiver_path, device_index) do
    {:via, Registry,
     {LogitechReceiver.Registry, "paired_device:#{receiver_path}:#{device_index}"}}
  end

  defp perform_ping(state) do
    now = System.system_time(:millisecond)

    # Send minimal HID++ ping to check device responsiveness
    # This is the lightest possible check - just send a GET_FEATURE request to feature 0
    result = send_minimal_ping(state.receiver_path, state.device_index)

    case result do
      {:ok, _response} ->
        old_status = state.status
        new_status = :online

        Logger.debug("Device #{state.device_index} (#{state.name}) is online")

        new_state = %{
          state
          | status: new_status,
            last_seen: now,
            last_ping: now,
            consecutive_ping_failures: 0
        }

        # Notify callbacks if status changed
        if old_status != new_status do
          notify_callbacks(state.callbacks, {:status_changed, state.device_index, new_status})
        end

        new_state

      {:error, _reason} ->
        Logger.debug("Device #{state.device_index} (#{state.name}) ping failed")

        # Increment consecutive failures counter
        new_failures = state.consecutive_ping_failures + 1

        # After 2 consecutive failures (1000ms total), mark device offline
        if new_failures >= 2 do
          old_status = state.status
          new_status = :offline

          Logger.info(
            "Device #{state.device_index} (#{state.name}) marked offline (#{new_failures} consecutive ping failures)"
          )

          new_state = %{
            state
            | status: new_status,
              last_ping: now,
              consecutive_ping_failures: new_failures
          }

          # Notify callbacks if status changed
          if old_status != new_status do
            notify_callbacks(state.callbacks, {:status_changed, state.device_index, new_status})
          end

          new_state
        else
          # Still online/unknown, just increment counter
          %{state | last_ping: now, consecutive_ping_failures: new_failures}
        end
    end
  end

  defp send_minimal_ping(receiver_path, device_index) do
    # Like Solaar's ping(): first clear any pending data in the input buffer
    # IMPORTANT: While clearing, preserve HID++ notifications by forwarding them
    # to the receiver. This prevents losing connection status changes during
    # buffer clearing when the device is actively being used (e.g., mouse movement).
    notification_callback = fn data ->
      # Forward buffered notifications to the receiver for processing
      # This matches Solaar's behavior of preserving notifications during buffer clear
      LogitechReceiver.Receiver.handle_buffered_notification(receiver_path, data)
    end

    HID.clear_input_buffer(receiver_path, notification_callback)

    # Implement Solaar's exact ping method: HID++ 1.0 GET_WIRELESS_DEVICE_STATUS (0x0010)
    # This is the ONLY method Solaar uses to detect if a device is online

    # Get random marker byte to identify our response
    marker_byte = :rand.uniform(256) - 1
    sw_id = HID.next_sw_id_for_ping()

    # Build request_id: 0x0010 | sw_id (matches Solaar exactly)
    request_id = 0x0010 ||| sw_id
    request_high = request_id >>> 8 &&& 0xFF
    request_low = request_id &&& 0xFF

    # HID++ 1.0 short message: [0x10, device_index, request_hi, request_lo, 0, 0, marker]
    request = <<0x10, device_index, request_high, request_low, 0x00, 0x00, marker_byte>>

    Logger.debug(
      "Pinging device #{device_index} with marker 0x#{Integer.to_string(marker_byte, 16)}"
    )

    # Write the ping request
    request_list = :binary.bin_to_list(request)

    case HID.hid_write(receiver_path, request_list) do
      :ok ->
        # Now loop reading until we find our ping response (like Solaar does)
        # Forward non-matching messages to notification callback
        ping_read_loop(
          receiver_path,
          device_index,
          request_high,
          request_low,
          marker_byte,
          # 4 second timeout
          4000,
          System.monotonic_time(:millisecond),
          notification_callback
        )

      {:error, reason} ->
        Logger.debug("Device #{device_index} ping write FAILED: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Implements Solaar's ping read loop: keep reading until we find the matching response
  # or timeout. Forward non-matching messages to notifications.
  defp ping_read_loop(
         receiver_path,
         device_index,
         request_high,
         request_low,
         marker_byte,
         total_timeout_ms,
         start_time,
         notification_callback
       ) do
    elapsed = System.monotonic_time(:millisecond) - start_time
    remaining = total_timeout_ms - elapsed

    if remaining <= 0 do
      Logger.debug("Device #{device_index} ping TIMEOUT")
      {:error, :timeout}
    else
      # Read one message with remaining timeout
      case HID.hid_read(receiver_path, remaining) do
        nil ->
          # Timeout - no more data
          Logger.debug("Device #{device_index} ping TIMEOUT (no data)")
          {:error, :timeout}

        {:ok, response} when byte_size(response) >= 2 ->
          # Check if this response is for our device
          <<_report_id::8, response_device::8, _rest::binary>> = response

          if response_device == device_index or response_device == 0xFF or
               response_device == bxor(device_index, 0xFF) do
            # This is for our device - check if it's our ping response
            case response do
              # HID++ 2.0 success response - check request_id and marker match
              <<_report_id, _dev_id, ^request_high, ^request_low, _p1, _p2, ^marker_byte,
                _rest::binary>> ->
                Logger.debug("Device #{device_index} ping SUCCESS (HID++ 2.0, marker matched)")
                {:ok, :online}

              # HID++ 1.0 error response (0x8F = error) - check request_id matches
              <<_report_id, _dev_id, 0x8F, ^request_high, ^request_low, error_code,
                _rest::binary>> ->
                cond do
                  # Error 0x02 = INVALID_SUB_ID - valid HID++ 1.0 device
                  error_code == 0x02 ->
                    Logger.debug("Device #{device_index} ping SUCCESS (HID++ 1.0)")
                    {:ok, :online}

                  # Error 0x06 = RESOURCE_ERROR or 0x0A = CONNECTION_REQUEST_FAILED = device offline
                  error_code in [0x06, 0x0A] ->
                    Logger.debug(
                      "Device #{device_index} OFFLINE (error 0x#{Integer.to_string(error_code, 16)})"
                    )

                    {:error, :device_offline}

                  true ->
                    Logger.debug(
                      "Device #{device_index} error 0x#{Integer.to_string(error_code, 16)}"
                    )

                    {:error, :ping_error}
                end

              # Not our ping response - forward as notification and keep looping
              _ ->
                Logger.debug(
                  "Device #{device_index} got non-ping response during ping, forwarding and continuing"
                )

                if HID.is_relevant_message?(response) and notification_callback do
                  try do
                    notification_callback.(response)
                  rescue
                    e ->
                      Logger.warning(
                        "Error in notification callback during ping loop: #{inspect(e)}"
                      )
                  end
                end

                # Keep reading
                ping_read_loop(
                  receiver_path,
                  device_index,
                  request_high,
                  request_low,
                  marker_byte,
                  total_timeout_ms,
                  start_time,
                  notification_callback
                )
            end
          else
            # Not for our device - forward if relevant and keep reading
            if HID.is_relevant_message?(response) and notification_callback do
              try do
                notification_callback.(response)
              rescue
                e ->
                  Logger.warning("Error in notification callback during ping loop: #{inspect(e)}")
              end
            end

            # Keep reading
            ping_read_loop(
              receiver_path,
              device_index,
              request_high,
              request_low,
              marker_byte,
              total_timeout_ms,
              start_time,
              notification_callback
            )
          end

        {:ok, _response} ->
          # Response too short, keep reading
          ping_read_loop(
            receiver_path,
            device_index,
            request_high,
            request_low,
            marker_byte,
            total_timeout_ms,
            start_time,
            notification_callback
          )

        {:error, reason} ->
          Logger.debug("Device #{device_index} ping read FAILED: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp notify_callbacks(callbacks, message) do
    Enum.each(callbacks, fn callback ->
      try do
        callback.(message)
      rescue
        e ->
          Logger.error("Exception in paired device callback: #{inspect(e)}")
      end
    end)
  end
end
