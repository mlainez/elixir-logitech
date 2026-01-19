defmodule LogitechReceiver.ReceiverManager do
  @moduledoc """
  Manages discovery and lifecycle of Logitech receivers.

  Automatically discovers connected receivers and provides access
  to paired devices through each receiver.
  """

  use GenServer
  require Logger
  alias LogitechReceiver.Receiver

  defmodule State do
    defstruct [
      # Map of path -> pid
      :receivers,
      # Map of path -> info (cached)
      :receiver_info_cache,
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
  List all discovered receivers.
  """
  def list_receivers do
    GenServer.call(__MODULE__, :list_receivers, 5000)
  end

  @doc """
  List all discovered receivers, raising on error.
  """
  def list_receivers! do
    case list_receivers() do
      {:ok, receivers} -> receivers
      {:error, reason} -> raise "Failed to list receivers: #{reason}"
    end
  end

  @doc """
  Get a specific receiver by path.
  """
  def get_receiver(receiver_path) do
    GenServer.call(__MODULE__, {:get_receiver, receiver_path}, 5000)
  end

  @doc """
  Refresh receiver discovery.
  """
  def refresh_receivers do
    GenServer.call(__MODULE__, :refresh_receivers, 5000)
  end

  @doc """
  List paired devices on a specific receiver.

  Can be called with:
  - A receiver path string: `list_paired_devices("/dev/hidraw9")`
  - An index (0-based): `list_paired_devices(0)` for the first receiver

  Returns information about devices paired to the receiver.
  """
  def list_paired_devices(receiver_index) when is_integer(receiver_index) do
    case list_receivers() do
      {:ok, receivers} ->
        case Enum.at(receivers, receiver_index) do
          nil ->
            {:error, "Receiver index #{receiver_index} out of range (0-#{length(receivers) - 1})"}

          receiver ->
            GenServer.call(__MODULE__, {:list_paired_devices, receiver.path}, 5000)
        end

      error ->
        error
    end
  end

  def list_paired_devices(receiver_path) when is_binary(receiver_path) do
    GenServer.call(__MODULE__, {:list_paired_devices, receiver_path}, 5000)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    scan_interval = opts[:scan_interval_ms] || 5000

    Logger.info("Initializing ReceiverManager with scan interval: #{scan_interval}ms")

    state = %State{
      receivers: %{},
      receiver_info_cache: %{},
      scan_interval_ms: scan_interval
    }

    # Start scanning
    send(self(), :scan_receivers)

    {:ok, state}
  end

  @impl true
  def handle_info(:scan_receivers, state) do
    new_state = discover_receivers(state)

    # Schedule next scan
    Process.send_after(self(), :scan_receivers, state.scan_interval_ms)

    {:noreply, new_state}
  end

  @impl true
  def handle_call(:list_receivers, _from, state) do
    # Get fresh info from each receiver to ensure accuracy
    updated_cache =
      Enum.reduce(state.receivers, state.receiver_info_cache, fn {path, _pid}, acc ->
        case Receiver.get_info(path) do
          {:ok, info} -> Map.put(acc, path, info)
          # Keep cached info on error
          _ -> acc
        end
      end)

    receivers_list =
      updated_cache
      |> Enum.map(fn {_path, info} -> info end)
      |> Enum.sort_by(& &1.path)

    {:reply, {:ok, receivers_list}, %{state | receiver_info_cache: updated_cache}}
  end

  def handle_call({:get_receiver, receiver_path}, _from, state) do
    pid = Map.get(state.receivers, receiver_path)
    {:reply, pid, state}
  end

  def handle_call(:refresh_receivers, _from, state) do
    new_state = discover_receivers(state)
    {:reply, :ok, new_state}
  end

  def handle_call({:list_paired_devices, receiver_path}, _from, state) do
    # Delegate to the receiver itself
    case Map.get(state.receivers, receiver_path) do
      nil -> {:reply, {:error, "Receiver not found"}, state}
      _pid -> {:reply, Receiver.list_paired_devices_internal(receiver_path), state}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp discover_receivers(state) do
    Logger.debug("Scanning for receivers...")

    case LogitechReceiver.HID.enumerate_devices() do
      {:ok, devices} ->
        # Start or verify receiver processes
        {new_receivers, new_cache} =
          Enum.reduce(devices, {state.receivers, state.receiver_info_cache}, fn device,
                                                                                {acc_receivers,
                                                                                 acc_cache} ->
            path = device.path

            # Only start if not already running
            if Map.has_key?(acc_receivers, path) do
              {acc_receivers, acc_cache}
            else
              # Open the device handle
              case LogitechReceiver.HID.open(path) do
                {:ok, handle} ->
                  case Receiver.start_link(%{
                         path: path,
                         name: device.name,
                         device_handle: handle
                       }) do
                    {:ok, pid} ->
                      Logger.debug("Started receiver process for #{path}")
                      # Cache receiver info
                      receiver_info = %Receiver.Info{
                        path: path,
                        name: device.name,
                        vendor_id: device.vendor_id,
                        product_id: device.product_id,
                        # Will be detected by Receiver
                        receiver_type: :unknown
                      }

                      {Map.put(acc_receivers, path, pid), Map.put(acc_cache, path, receiver_info)}

                    {:error, reason} ->
                      Logger.warning("Failed to start receiver #{path}: #{inspect(reason)}")
                      LogitechReceiver.HID.close(handle)
                      {acc_receivers, acc_cache}
                  end

                {:error, reason} ->
                  Logger.warning("Failed to open receiver #{path}: #{inspect(reason)}")
                  {acc_receivers, acc_cache}
              end
            end
          end)

        %{state | receivers: new_receivers, receiver_info_cache: new_cache}

      {:error, reason} ->
        Logger.error("Receiver enumeration failed: #{inspect(reason)}")
        state
    end
  end
end
