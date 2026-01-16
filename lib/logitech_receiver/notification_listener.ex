defmodule LogitechReceiver.NotificationListener do
  @moduledoc """
  Listens for HID++ notifications from Logitech devices.

  Detects WIRELESS_DEVICE_STATUS events that indicate device activity:
  - Device powered on
  - Device wake from sleep
  - Device requesting reconfiguration
  """

  use GenServer
  require Logger
  import Bitwise

  @type notification :: {
    report_id :: integer,
    device_number :: integer,
    feature :: integer,
    function :: integer,
    data :: binary
  }

  defmodule State do
    defstruct [
      :device_path,
      :device_handle,
      :callback,
      :active,
      :io_device
    ]
  end

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: via_tuple(opts[:device_path]))
  end

  def stop(device_path) do
    GenServer.stop(via_tuple(device_path))
  end

  @doc """
  Listen for notifications from a device.

  The callback function receives:
  {:notification, report_id, device_number, feature, function, data}
  """
  def listen(device_path, callback_fun) do
    via = via_tuple(device_path)
    GenServer.cast(via, {:set_callback, callback_fun})
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    device_path = opts[:device_path]
    device_handle = opts[:device_handle]

    Logger.info("Starting notification listener for #{device_path}")

    io_device =
      case :file.open(String.to_charlist(device_path), [:read, :raw, :binary]) do
        {:ok, fd} -> fd
        {:error, reason} ->
          Logger.warning("Failed to open #{device_path} for notifications: #{inspect(reason)}")
          nil
      end

    state = %State{
      device_path: device_path,
      device_handle: device_handle,
      callback: nil,
      active: true,
      io_device: io_device
    }

    # Start reading notifications
    send(self(), :read_notification)

    {:ok, state}
  end

  @impl true
  def handle_info(:read_notification, %State{active: false} = state) do
    {:noreply, state}
  end

  def handle_info(:read_notification, %State{io_device: nil} = state) do
    Process.send_after(self(), :read_notification, 1000)
    {:noreply, state}
  end

  def handle_info(:read_notification, state) do
    case :file.read(state.io_device, 32) do
      {:ok, data} when byte_size(data) >= 5 ->
        parse_and_dispatch(state, data)
        Process.send_after(self(), :read_notification, 10)
        {:noreply, state}

      {:ok, _short} ->
        Process.send_after(self(), :read_notification, 50)
        {:noreply, state}

      :eof ->
        Process.send_after(self(), :read_notification, 1000)
        {:noreply, state}

      {:error, reason} ->
        Logger.debug("Notification read error on #{state.device_path}: #{inspect(reason)}")
        Process.send_after(self(), :read_notification, 200)
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:set_callback, callback}, state) do
    {:noreply, %{state | callback: callback}}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    {:reply, {:ok, state.active}, state}
  end

  @impl true
  def terminate(_reason, %State{io_device: io_device}) do
    if io_device, do: :file.close(io_device)
    :ok
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp via_tuple(device_path) do
    {:via, Registry, {LogitechReceiver.Registry, "listener:#{device_path}"}}
  end

  defp parse_and_dispatch(%State{callback: nil}, _data), do: :ok

  defp parse_and_dispatch(%State{callback: callback, device_path: path}, data) do
    case data do
      # DJ input message (0x20 = device input like keypresses, mouse movement)
      # When we receive this, it means the device is active on the current host
      <<report_id::8, device_id::8, rest::binary>> when report_id == 0x20 ->
        # DJ input - device is active on current host
        callback.({:device_activity, device_id, rest})

      # HID++ notification (0x10 short, 0x11 long messages)
      # Also treat HID++ short messages as device activity (device is communicating)
      <<report_id::8, device_id::8, feature_hi::8, feature_lo::8, function::8, payload::binary>>
      when report_id in [0x10, 0x11] ->
        feature = (feature_hi <<< 8) ||| feature_lo
        # Also send activity callback for HID++ messages - they indicate device communication
        callback.({:device_activity, device_id, ""})
        callback.({:notification, report_id, device_id, feature, function, payload})

      # DEBUG: unknown message - log it
      <<report_id::8, device_id::8, rest::binary>> ->
        size = min(byte_size(rest), 10)
        <<sample::binary-size(size), _::binary>> = rest
        hex_rest = sample |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
        Logger.debug("[#{path}] Unknown report_id=0x#{Integer.to_string(report_id, 16)} device_id=#{device_id} rest=[#{hex_rest}...]")
        :ok

      _ ->
        :ok
    end
  end
end
