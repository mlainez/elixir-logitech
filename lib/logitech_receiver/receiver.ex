defmodule LogitechReceiver.Receiver do
  @moduledoc """
  Represents a single Logitech receiver (USB dongle).

  Handles communication with the receiver and monitoring of device activity.
  """

  use GenServer
  require Logger
  alias LogitechReceiver.{HIDpp, NotificationListener}

  defmodule Info do
    @moduledoc """
    Public information about a receiver.
    """
    defstruct [
      :path,
      :name,
      :receiver_type,
      :activity_counter
    ]
  end

  defmodule State do
    defstruct [
      :path,
      :device_handle,
      :name,
      :receiver_type,
      :activity_counter,
      :callbacks,
      :listener_pid
    ]
  end

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: via_tuple(opts[:path]))
  end

  def stop(device_path) do
    GenServer.stop(via_tuple(device_path))
  end

  @doc """
  Get the current device state.
  """
  def get_state(device_path) do
    GenServer.call(via_tuple(device_path), :get_state, 5000)
  end

  @doc """
  Get public information about the receiver.
  """
  def get_info(device_path) do
    case get_state(device_path) do
      {:ok, state} ->
        {:ok, %Info{
          path: state.path,
          name: state.name,
          receiver_type: state.receiver_type,
          activity_counter: state.activity_counter
        }}
      error -> error
    end
  end

  @doc """
  Get a receiver.
  
  Can be called with:
  - A receiver path string: `get_receiver("/dev/hidraw9")`
  - An index (0-based): `get_receiver(0)` for the first receiver
  
  Returns public information about the receiver.
  """
  def get_receiver(receiver_identifier) do
    LogitechReceiver.ReceiverManager.get_receiver(receiver_identifier)
  end

  @doc """
  List paired devices on this receiver.

  Can be called with:
  - A receiver path string: `list_paired_devices("/dev/hidraw9")`
  - An index (0-based): `list_paired_devices(0)` for the first receiver

  Returns information about devices paired to the receiver.
  """
  def list_paired_devices(receiver_index) when is_integer(receiver_index) do
    case LogitechReceiver.ReceiverManager.list_receivers() do
      {:ok, receivers} ->
        case Enum.at(receivers, receiver_index) do
          nil ->
            {:error, "Receiver index #{receiver_index} out of range (0-#{length(receivers) - 1})"}

          receiver ->
            LogitechReceiver.ReceiverManager.list_paired_devices(receiver.path)
        end

      error ->
        error
    end
  end

  def list_paired_devices(receiver_path) when is_binary(receiver_path) do
    LogitechReceiver.ReceiverManager.list_paired_devices(receiver_path)
  end

  @doc """
  Register a callback for device status changes.

  Callback receives messages like:
  {:device_active, device_id}
  {:device_activity, device_id, counter}
  """
  def on_status_change(device_path, callback_fun) do
    GenServer.cast(via_tuple(device_path), {:register_callback, callback_fun})
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    path = opts[:path]
    Logger.info("Initializing receiver: #{path}")

    # Detect receiver type
    receiver_type = detect_receiver_type(path)

    state = %State{
      path: path,
      device_handle: opts[:device_handle],
      name: opts[:name] || "Unknown Receiver",
      receiver_type: receiver_type,
      activity_counter: 0,
      callbacks: [],
      listener_pid: nil
    }

    # Start notification listener
    listener_opts = [device_path: path, device_handle: opts[:device_handle]]
    case NotificationListener.start_link(listener_opts) do
      {:ok, listener_pid} ->
        Logger.info("Started notification listener for #{path}")
        device_pid = self()
        NotificationListener.listen(path, fn
          {:notification, report_id, device_id, feature, function, data} ->
            send(device_pid, {:notification, report_id, device_id, feature, function, data})
          {:device_activity, device_id, data} ->
            send(device_pid, {:device_activity, device_id, data})
        end)
        {:ok, %{state | listener_pid: listener_pid}}

      {:error, reason} ->
         Logger.warning("Failed to start notification listener: #{inspect(reason)}")
        {:ok, state}
    end
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, {:ok, state}, state}
  end

  @impl true
  def handle_cast({:register_callback, callback}, state) do
    new_callbacks = [callback | state.callbacks]
    {:noreply, %{state | callbacks: new_callbacks}}
  end

  @impl true
  def handle_info({:notification, _report_id, device_id, feature, _function, _payload}, state) do
    # All HID++ notifications indicate device communication
    # Treat as activity regardless of feature
    new_counter = state.activity_counter + 1
    notify_callbacks(state.callbacks, {:device_active, device_id})

    # Also send detailed notification for specific handlers
    cond do
      feature == HIDpp.feature_wireless_device_status() ->
        notify_callbacks(state.callbacks, {:device_activity, device_id, new_counter})

      true ->
        :ok
    end

    {:noreply, %{state | activity_counter: new_counter}}
  end

  def handle_info({:device_activity, device_id, _data}, state) do
    # DJ input message - device is active on current host
    new_counter = state.activity_counter + 1
    notify_callbacks(state.callbacks, {:device_active, device_id})
    {:noreply, %{state | activity_counter: new_counter}}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp via_tuple(device_path) do
    {:via, Registry, {LogitechReceiver.Registry, "receiver:#{device_path}"}}
  end

  defp notify_callbacks(callbacks, message) do
    Enum.each(callbacks, fn callback ->
      try do
        callback.(message)
      rescue
        e ->
          Logger.error("Exception in receiver callback: #{inspect(e)}")
      end
    end)
  end

  defp detect_receiver_type(receiver_path) do
    alias LogitechReceiver.{HID, HIDpp}

    # Try to read Bolt unique ID register (0x2FB)
    # If it succeeds with a long message (0x11), it's a Bolt receiver
    # If it returns an error (0x8F), it's a Unifying receiver
    result = HID.read_register(receiver_path, HIDpp.register_bolt_unique_id(), 0x00)

    case result do
      {:ok, <<0x11, _rest::binary>>} ->
        Logger.debug("Detected Bolt receiver: #{receiver_path}")
        :bolt

      {:ok, <<0x10, _device_id, 0x8F, _rest::binary>>} ->
        Logger.debug("Detected Unifying receiver: #{receiver_path}")
        :unifying

      _ ->
        Logger.debug("Could not determine receiver type for #{receiver_path}, defaulting to Unifying")
        :unifying
    end
  end
end
