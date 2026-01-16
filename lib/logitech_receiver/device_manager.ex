defmodule LogitechReceiver.DeviceManager do
  @moduledoc """
  Manages discovery and lifecycle of Logitech devices.

  Automatically discovers connected receivers and devices,
  and maintains their state for activity detection.
  """

  use GenServer
  require Logger
  alias LogitechReceiver.Device

  defmodule State do
    defstruct [
      :devices,
      :scan_interval_ms
    ]
  end

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  List all discovered devices.
  """
  def list_devices do
    GenServer.call(__MODULE__, :list_devices, 5000)
  end

  @doc """
  Get a specific device by path.
  """
  def get_device(device_path) do
    GenServer.call(__MODULE__, {:get_device, device_path}, 5000)
  end

  @doc """
  Refresh device discovery.
  """
  def refresh_devices do
    GenServer.call(__MODULE__, :refresh_devices, 5000)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    scan_interval = opts[:scan_interval_ms] || 5000

    Logger.info("Initializing DeviceManager with scan interval: #{scan_interval}ms")

    # Create registry for device processes
    {:ok, _} = Registry.start_link(keys: :unique, name: LogitechReceiver.Registry)

    state = %State{
      devices: %{},
      scan_interval_ms: scan_interval
    }

    # Start scanning
    send(self(), :scan_devices)

    {:ok, state}
  end

  @impl true
  def handle_info(:scan_devices, state) do
    new_state = discover_devices(state)

    # Schedule next scan
    Process.send_after(self(), :scan_devices, state.scan_interval_ms)

    {:noreply, new_state}
  end

  @impl true
  def handle_call(:list_devices, _from, state) do
    devices_list =
      state.devices
      |> Enum.map(fn {path, _pid} -> path end)
      |> Enum.sort()

    {:reply, {:ok, devices_list}, state}
  end

  def handle_call({:get_device, device_path}, _from, state) do
    case Map.get(state.devices, device_path) do
      nil -> {:reply, {:error, "Device not found"}, state}
      pid -> {:reply, {:ok, pid}, state}
    end
  end

  def handle_call(:refresh_devices, _from, state) do
    new_state = discover_devices(state)
    {:reply, :ok, new_state}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp discover_devices(state) do
    Logger.debug("Scanning for devices...")

    case LogitechReceiver.HID.enumerate_devices() do
      {:ok, devices} ->
        # Start or verify device processes
        new_devices =
          Enum.reduce(devices, state.devices, fn device, acc ->
            path = device.path

            # Only start if not already running
            if Map.has_key?(acc, path) do
              acc
            else
              # Open the device handle
              case LogitechReceiver.HID.open(path) do
                {:ok, handle} ->
                  case Device.start_link(%{
                    path: path,
                    name: device.name,
                    kind: :receiver,
                    device_handle: handle
                  }) do
                    {:ok, pid} ->
                      Logger.debug("Started device process for #{path}")
                      Map.put(acc, path, pid)

                    {:error, reason} ->
                      Logger.warning("Failed to start device #{path}: #{inspect(reason)}")
                      LogitechReceiver.HID.close(handle)
                      acc
                  end

                {:error, reason} ->
                  Logger.warning("Failed to open device #{path}: #{inspect(reason)}")
                  acc
              end
            end
          end)

        %{state | devices: new_devices}

      {:error, reason} ->
        Logger.error("Device enumeration failed: #{inspect(reason)}")
        state
    end
  end
end
