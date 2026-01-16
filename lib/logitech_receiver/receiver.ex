defmodule LogitechReceiver.Receiver do
  @moduledoc """
  Represents a single Logitech receiver (USB dongle).

  Handles communication with the receiver and monitoring of device activity.
  """

  use GenServer
  require Logger
  alias LogitechReceiver.{HIDpp, NotificationListener}

  defmodule State do
    defstruct [
      :path,
      :device_handle,
      :device_number,
      :name,
      :kind,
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

    state = %State{
      path: path,
      device_handle: opts[:device_handle],
      name: opts[:name] || "Unknown Receiver",
      kind: opts[:kind],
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
end
