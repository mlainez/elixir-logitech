defmodule LogitechReceiver.Receiver do
  @moduledoc """
  Represents a single Logitech receiver (USB dongle).

  Handles communication with the receiver and monitoring of device activity.
  """

  use GenServer
  require Logger
  import Bitwise
  alias LogitechReceiver.{HIDpp, PairedDevice}

  defmodule Info do
    @moduledoc """
    Public information about a receiver.
    """
    defstruct [
      :path,
      :name,
      :receiver_type,
      :vendor_id,
      :product_id
    ]
  end

  defmodule State do
    defstruct [
      :path,
      :device_handle,
      :name,
      :receiver_type,
      :callbacks,
      # Map of device_index -> PairedDevice PID
      :paired_devices,
      # Timer for periodic device enumeration
      :scan_devices_timer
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
  Can accept either a device path (string) or a PID.
  """
  def get_state(pid) when is_pid(pid) do
    GenServer.call(pid, :get_state, 5000)
  end

  def get_state(device_path) when is_binary(device_path) do
    GenServer.call(via_tuple(device_path), :get_state, 5000)
  end

  @doc """
  Get all paired devices with their online/offline status.
  """
  def get_paired_devices_status(receiver_path) do
    GenServer.call(via_tuple(receiver_path), :get_paired_devices_status, 5000)
  end

  @doc false
  def list_paired_devices_internal(receiver_path) do
    GenServer.call(via_tuple(receiver_path), :list_paired_devices_internal, 5000)
  end

  @doc """
  Get public information about the receiver.
  """
  def get_info(device_path) do
    case get_state(device_path) do
      {:ok, state} ->
        {:ok,
         %Info{
           path: state.path,
           name: state.name,
           receiver_type: state.receiver_type
         }}

      error ->
        error
    end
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
  def on_status_change(pid, callback_fun) when is_pid(pid) do
    GenServer.cast(pid, {:register_callback, callback_fun})
  end

  def on_status_change(device_path, callback_fun) when is_binary(device_path) do
    GenServer.cast(via_tuple(device_path), {:register_callback, callback_fun})
  end

  @doc """
  Handle a buffered notification that was read during buffer clearing.
  This allows preserving important HID++ messages that would otherwise be lost.
  Called from PairedDevice during ping buffer clearing (matches Solaar's behavior).
  """
  def handle_buffered_notification(receiver_path, data) do
    # Send notification data to the receiver GenServer for processing
    # Use send instead of cast for minimal overhead
    case Registry.lookup(LogitechReceiver.Registry, "receiver:#{receiver_path}") do
      [{pid, _}] -> send(pid, {:notification_data, data})
      # Receiver not found, silently ignore
      [] -> :ok
    end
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
      callbacks: [],
      paired_devices: %{},
      scan_devices_timer: nil
    }

    # Discover paired devices
    send(self(), :scan_paired_devices)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  def handle_call(:get_paired_devices_status, _from, state) do
    # Return cached paired devices list without making individual calls
    devices_status =
      state.paired_devices
      |> Enum.map(fn {_device_index, device_info} -> device_info end)
      |> Enum.sort_by(& &1.index)

    {:reply, {:ok, devices_status}, state}
  end

  def handle_call(:list_paired_devices_internal, _from, state) do
    devices_list =
      Enum.map(state.paired_devices, fn {_device_index, device_info} ->
        device_info
      end)

    {:reply, {:ok, devices_list}, state}
  end

  @impl true
  def handle_cast({:register_callback, callback}, state) do
    new_callbacks = [callback | state.callbacks]
    {:noreply, %{state | callbacks: new_callbacks}}
  end

  @impl true
  def handle_info(:scan_paired_devices, state) do
    Logger.info(
      "Scanning paired devices on #{state.path} (receiver_type: #{state.receiver_type})"
    )

    # Cancel existing timer if any
    if state.scan_devices_timer do
      Process.cancel_timer(state.scan_devices_timer)
    end

    # Enumerate paired devices in a separate process to avoid blocking the GenServer
    receiver_pid = self()
    receiver_type = state.receiver_type
    receiver_path = state.path

    spawn(fn ->
      Logger.debug("Enumerating paired devices for #{receiver_path} (type: #{receiver_type})")

      case enumerate_paired_devices(state) do
        {:ok, devices} ->
          Logger.info(
            "Found #{length(devices)} paired device(s) on #{receiver_path}: #{inspect(Enum.map(devices, & &1.name))}"
          )

          send(receiver_pid, {:paired_devices_enumerated, devices})

        {:error, reason} ->
          # Broken pipe is expected for non-receiver HID interfaces (keyboard/mouse interfaces)
          log_level =
            if is_list(reason) and to_string(reason) =~ "pipe", do: :debug, else: :warning

          Logger.log(
            log_level,
            "Failed to enumerate paired devices on #{receiver_path}: #{inspect(reason)}"
          )
      end
    end)

    # No more rescans - paired devices are static
    {:noreply, %{state | scan_devices_timer: nil}}
  end

  def handle_info({:paired_devices_enumerated, devices}, state) do
    Logger.info("Processing #{length(devices)} enumerated device(s) on #{state.path}")

    # Start a PairedDevice GenServer for each device
    paired_devices =
      Enum.reduce(devices, state.paired_devices, fn device_info, acc ->
        Logger.debug(
          "Starting PairedDevice GenServer for #{device_info.name} (index #{device_info.index})"
        )

        case start_paired_device(state.path, device_info) do
          {:ok, _pid} ->
            Logger.debug("Successfully started PairedDevice for #{device_info.name}")
            Map.put(acc, device_info.index, device_info)

          {:error, reason} ->
            Logger.warning(
              "Failed to start paired device #{device_info.index} (#{device_info.name}): #{inspect(reason)}"
            )

            acc
        end
      end)

    Logger.info("Paired devices state updated: #{map_size(paired_devices)} active device(s)")
    {:noreply, %{state | paired_devices: paired_devices}}
  end

  def handle_info({:notification_data, data}, state) do
    parse_and_dispatch_notification(state, data)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.scan_devices_timer, do: Process.cancel_timer(state.scan_devices_timer)
    :ok
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp via_tuple(device_path) do
    {:via, Registry, {LogitechReceiver.Registry, "receiver:#{device_path}"}}
  end

  defp start_paired_device(receiver_path, device_info) do
    opts = [
      receiver_path: receiver_path,
      device_index: device_info.index,
      wpid: device_info.wpid,
      device_type: device_info.device_type,
      name: device_info.name
    ]

    case PairedDevice.start_link(opts) do
      {:ok, pid} ->
        Logger.info(
          "Started paired device manager for #{device_info.name} (device #{device_info.index})"
        )

        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Logger.debug("Paired device #{device_info.index} already started")
        {:ok, pid}

      error ->
        error
    end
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
        Logger.debug(
          "Could not determine receiver type for #{receiver_path}, defaulting to Unifying"
        )

        :unifying
    end
  end

  defp parse_and_dispatch_notification(state, data) do
    case data do
      # DJ input message (0x20 = device input like keypresses, mouse movement)
      <<report_id::8, device_id::8, rest::binary>> when report_id == 0x20 ->
        notify_callbacks(state.callbacks, {:device_activity, device_id, rest})
        PairedDevice.mark_active(state.path, device_id)

      # HID++ notification (0x10 short, 0x11 long messages)
      <<report_id::8, device_id::8, feature_hi::8, feature_lo::8, function::8, payload::binary>>
      when report_id in [0x10, 0x11] ->
        feature = feature_hi <<< 8 ||| feature_lo
        notify_callbacks(state.callbacks, {:device_activity, device_id, ""})

        notify_callbacks(
          state.callbacks,
          {:notification, report_id, device_id, feature, function, payload}
        )

        PairedDevice.mark_active(state.path, device_id)

      # Unknown message
      <<report_id::8, device_id::8, rest::binary>> ->
        size = min(byte_size(rest), 10)
        <<sample::binary-size(size), _::binary>> = rest

        hex_rest =
          sample
          |> :binary.bin_to_list()
          |> Enum.map(&Integer.to_string(&1, 16))
          |> Enum.join(" ")

        Logger.debug(
          "[#{state.path}] Unknown report_id=0x#{Integer.to_string(report_id, 16)} device_id=#{device_id} rest=[#{hex_rest}...]"
        )

      _ ->
        :ok
    end
  end

  defp enumerate_paired_devices(state) do
    alias LogitechReceiver.{HID, HIDpp}

    # First, read register 0x02 to get connection count
    Logger.debug("[enumerate] Step 1: Reading connection count from #{state.path}")

    case HID.read_register(state.path, HIDpp.register_receiver_connection()) do
      {:ok, response} when byte_size(response) >= 6 ->
        Logger.debug(
          "[enumerate] Step 2: Got connection count response (#{byte_size(response)} bytes)"
        )

        case response do
          <<_report_id, _device_id, _reg_hi, _reg_lo, _param0, connection_count, _rest::binary>> ->
            Logger.debug(
              "[enumerate] Step 3: Receiver #{state.path} has #{connection_count} paired device(s)"
            )

            devices =
              if connection_count > 0 do
                1..connection_count
                |> Enum.map(fn device_number ->
                  get_device_pairing_info(state, device_number)
                end)
                |> Enum.filter(&(&1 != nil))
                |> Enum.uniq_by(& &1.wpid)
              else
                []
              end

            {:ok, devices}

          _ ->
            {:error, "Unexpected response format"}
        end

      {:error, reason} ->
        # Broken pipe means this is not a receiver (likely keyboard/mouse HID interface)
        log_level = if is_list(reason) and to_string(reason) =~ "pipe", do: :debug, else: :warning
        Logger.log(log_level, "[enumerate] Failed to read connection count: #{inspect(reason)}")
        {:error, reason}

      _ ->
        Logger.warning("[enumerate] Invalid response from receiver")
        {:error, "Invalid response from receiver"}
    end
  end

  defp get_device_pairing_info(state, device_number) do
    alias LogitechReceiver.{HID, HIDpp}

    Logger.debug("[pairing_info] Getting info for device ##{device_number} on #{state.path}")

    {register, sub_offset, index_offset} =
      case state.receiver_type do
        :bolt -> {HIDpp.register_receiver_info(), HIDpp.sub_register_bolt_pairing_info(), 0}
        :unifying -> {HIDpp.register_receiver_info(), HIDpp.sub_register_pairing_info(), -1}
      end

    sub_register = sub_offset + device_number + index_offset

    Logger.debug(
      "[pairing_info] Reading register 0x#{Integer.to_string(register, 16)}, sub 0x#{Integer.to_string(sub_register, 16)}"
    )

    case HID.read_register(state.path, register, sub_register) do
      {:ok, response} when byte_size(response) >= 7 ->
        case {state.receiver_type, response} do
          {:bolt,
           <<0x11, _device_id, _reg_hi, _reg_lo, _sub, kind, wpid_lo, wpid_hi,
             _serial::binary-size(4), _rest::binary>>} ->
            wpid = :binary.decode_unsigned(<<wpid_hi, wpid_lo>>, :big)
            device_type = kind &&& 0x0F

            if wpid == 0 or wpid == 0xFFFF do
              nil
            else
              %{
                index: device_number,
                wpid: String.pad_leading(Integer.to_string(wpid, 16), 4, "0") |> String.upcase(),
                device_type: parse_device_type(device_type),
                name: get_device_name(state, device_number, wpid)
              }
            end

          {:unifying,
           <<0x11, _device_id, _reg_hi, _reg_lo, _sub, _default_report, wpid_hi, wpid_lo, _res1,
             _res2, _res3, device_type, _rest::binary>>} ->
            wpid = :binary.decode_unsigned(<<wpid_hi, wpid_lo>>, :big)

            if wpid == 0 or wpid == 0xFFFF do
              nil
            else
              %{
                index: device_number,
                wpid: String.pad_leading(Integer.to_string(wpid, 16), 4, "0") |> String.upcase(),
                device_type: parse_device_type(device_type),
                name: get_device_name(state, device_number, wpid)
              }
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp get_device_name(state, device_number, wpid) do
    alias LogitechReceiver.{HID, HIDpp}

    {register, sub_offset, index_offset, param} =
      case state.receiver_type do
        # Bolt uses param 0x01 for device name reads (per Solaar)
        :bolt -> {HIDpp.register_receiver_info(), HIDpp.sub_register_bolt_device_name(), 0, 0x01}
        :unifying -> {HIDpp.register_receiver_info(), HIDpp.sub_register_device_name(), -1, 0x00}
      end

    sub_register = sub_offset + device_number + index_offset

    Logger.debug(
      "Device #{device_number}: reading name from register 0x#{Integer.to_string(register, 16)}, sub 0x#{Integer.to_string(sub_register, 16)}, param 0x#{Integer.to_string(param, 16)}"
    )

    case HID.read_register(state.path, register, sub_register, param) do
      {:ok, response} when byte_size(response) >= 4 ->
        Logger.debug(
          "Device #{device_number}: HID++ 1.0 register response: #{Base.encode16(response)}"
        )

        case response do
          # Long message format (0x11) with Bolt param (0x01)
          <<0x11, _device_id, _reg_hi, _reg_lo, _sub, 0x01, name_length, name_data::binary>>
          when name_length > 0 and name_length <= byte_size(name_data) ->
            # Extract the name bytes
            <<name_bytes::binary-size(name_length), _rest::binary>> = name_data

            # Remove only trailing null bytes, not all null bytes
            cleaned =
              name_bytes
              |> :binary.bin_to_list()
              |> Enum.reverse()
              |> Enum.drop_while(&(&1 == 0))
              |> Enum.reverse()
              |> :binary.list_to_bin()

            case String.valid?(cleaned) do
              true ->
                trimmed = String.trim(cleaned)

                if trimmed != "" and String.printable?(trimmed) do
                  Logger.debug(
                    "Device #{device_number}: got name via HID++ 1.0 (long, Bolt): '#{trimmed}'"
                  )

                  trimmed
                else
                  Logger.debug(
                    "Device #{device_number}: HID++ 1.0 (long, Bolt) name empty or non-printable"
                  )

                  try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
                end

              false ->
                Logger.debug(
                  "Device #{device_number}: HID++ 1.0 (long, Bolt) returned invalid UTF-8: #{inspect(name_bytes)}"
                )

                try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
            end

          # Long message format (0x11) without Bolt param (Unifying format)
          # In this case, byte 5 is the name_length directly
          <<0x11, _device_id, _reg_hi, _reg_lo, _sub, name_length, name_data::binary>>
          when name_length > 0 and name_length <= byte_size(name_data) ->
            # Extract the name bytes
            <<name_bytes::binary-size(name_length), _rest::binary>> = name_data

            # Remove only trailing null bytes, not all null bytes
            cleaned =
              name_bytes
              |> :binary.bin_to_list()
              |> Enum.reverse()
              |> Enum.drop_while(&(&1 == 0))
              |> Enum.reverse()
              |> :binary.list_to_bin()

            case String.valid?(cleaned) do
              true ->
                trimmed = String.trim(cleaned)

                if trimmed != "" and String.printable?(trimmed) do
                  Logger.debug(
                    "Device #{device_number}: got name via HID++ 1.0 (long, Unifying): '#{trimmed}'"
                  )

                  trimmed
                else
                  Logger.debug(
                    "Device #{device_number}: HID++ 1.0 (long) name empty or non-printable"
                  )

                  try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
                end

              false ->
                Logger.debug(
                  "Device #{device_number}: HID++ 1.0 (long) returned invalid UTF-8: #{inspect(name_bytes)}"
                )

                try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
            end

          # Short message format (0x10) - Unifying typically uses this
          <<0x10, _device_id, _reg_hi, _reg_lo, _sub, name_length, name_data::binary>>
          when name_length > 0 and name_length <= byte_size(name_data) ->
            # Extract the name bytes
            <<name_bytes::binary-size(name_length), _rest::binary>> = name_data

            # Remove only trailing null bytes, not all null bytes
            cleaned =
              name_bytes
              |> :binary.bin_to_list()
              |> Enum.reverse()
              |> Enum.drop_while(&(&1 == 0))
              |> Enum.reverse()
              |> :binary.list_to_bin()

            case String.valid?(cleaned) do
              true ->
                trimmed = String.trim(cleaned)

                if trimmed != "" and String.printable?(trimmed) do
                  Logger.debug("Device #{device_number}: got name via HID++ 1.0: '#{trimmed}'")
                  trimmed
                else
                  Logger.debug(
                    "Device #{device_number}: HID++ 1.0 (long, Unifying) name empty or non-printable"
                  )

                  try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
                end

              false ->
                Logger.debug(
                  "Device #{device_number}: HID++ 1.0 (long, Unifying) returned invalid UTF-8: #{inspect(name_bytes)}"
                )

                try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
            end

          _ ->
            try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
        end

      _ ->
        try_bolt_hidpp20_name(state.path, device_number, state.receiver_type, wpid)
    end
  end

  defp try_bolt_hidpp20_name(receiver_path, device_number, _receiver_type, wpid) do
    # Try HID++ 2.0 as fallback with retry for both Bolt and Unifying
    name =
      retry_get_name(
        fn ->
          case get_device_name_hidpp20(receiver_path, device_number) do
            {:ok, name} when is_binary(name) and name != "" ->
              {:ok, name}

            _ ->
              case get_device_friendly_name_hidpp20(receiver_path, device_number) do
                {:ok, friendly} when is_binary(friendly) and friendly != "" ->
                  {:ok, friendly}

                error ->
                  error
              end
          end
        end,
        2
      )

    case name do
      {:ok, n} -> n
      _ -> fallback_name_by_wpid(wpid)
    end
  end

  defp retry_get_name(fun, retries) when retries > 0 do
    case fun.() do
      {:ok, _} = success ->
        success

      _error ->
        Logger.debug("Name retrieval failed, retrying (#{retries} left)...")
        Process.sleep(50)
        retry_get_name(fun, retries - 1)
    end
  end

  defp retry_get_name(fun, 0) do
    fun.()
  end

  defp fallback_name_by_wpid(_), do: "Unknown Device"

  defp get_device_name_hidpp20(receiver_path, device_number) do
    alias LogitechReceiver.{HID, HIDpp}

    case find_feature_index(receiver_path, device_number, HIDpp.feature_device_name()) do
      {:ok, feature_index} ->
        Logger.info(
          "Device #{device_number}: attempting HID++ 2.0 DEVICE_NAME read at feature index #{feature_index}"
        )

        case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x00) do
          {:ok, name_info} ->
            Logger.info(
              "Device #{device_number}: DEVICE_NAME info response: [#{Base.encode16(name_info)}]"
            )

            case name_info do
              <<name_length, _max_length, _rest::binary>> when name_length > 0 ->
                Logger.info("Device #{device_number}: name_length=#{name_length}")

                # Try function 0x01 to get the complete name
                Logger.info("Device #{device_number}: trying function 0x01 to fetch name")

                case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x01) do
                  {:ok, name_data} ->
                    Logger.info(
                      "Device #{device_number}: function 0x01 response (#{byte_size(name_data)} bytes): [#{Base.encode16(name_data)}]"
                    )

                    trimmed = name_data |> String.trim(<<0>>) |> String.trim()

                    if trimmed == "" do
                      Logger.info(
                        "Device #{device_number}: function 0x01 returned empty after trim"
                      )

                      fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length)
                    else
                      Logger.info("Device #{device_number}: function 0x01 name: '#{trimmed}'")
                      {:ok, trimmed}
                    end

                  {:error, reason} ->
                    Logger.info(
                      "Device #{device_number}: function 0x01 failed: #{inspect(reason)}, trying offset-based"
                    )

                    fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length)
                end

              <<0>> ->
                Logger.info("Device #{device_number}: name_length=0")
                {:error, :zero_length}

              other ->
                Logger.info(
                  "Device #{device_number}: unexpected name info format: [#{Base.encode16(other)}]"
                )

                {:error, :bad_name_info}
            end

          {:error, reason} ->
            Logger.info(
              "Device #{device_number}: HID++ 2.0 name info read failed: #{inspect(reason)}"
            )

            {:error, reason}
        end

      error ->
        Logger.info("Device #{device_number}: feature index lookup failed: #{inspect(error)}")
        error
    end
  end

  defp get_device_friendly_name_hidpp20(receiver_path, device_number) do
    alias LogitechReceiver.{HID, HIDpp}

    case find_feature_index(receiver_path, device_number, HIDpp.feature_device_friendly_name()) do
      {:ok, feature_index} ->
        Logger.info(
          "Device #{device_number}: attempting HID++ 2.0 DEVICE_FRIENDLY_NAME read at feature index #{feature_index}"
        )

        case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x00) do
          {:ok, _info} ->
            # Try function 0x01 to get the friendly name directly
            Logger.info("Device #{device_number}: trying function 0x01 to fetch friendly name")

            case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x01) do
              {:ok, name_data} ->
                Logger.info(
                  "Device #{device_number}: friendly name function 0x01 response (#{byte_size(name_data)} bytes): [#{Base.encode16(name_data)}]"
                )

                trimmed = name_data |> String.trim(<<0>>) |> String.trim()

                if trimmed == "" do
                  Logger.info("Device #{device_number}: friendly name is empty")
                  {:error, :no_friendly_name}
                else
                  Logger.info("Device #{device_number}: friendly name: '#{trimmed}'")
                  {:ok, trimmed}
                end

              {:error, reason} ->
                Logger.info(
                  "Device #{device_number}: friendly name function 0x01 failed: #{inspect(reason)}"
                )

                {:error, reason}
            end

          {:error, reason} ->
            Logger.info(
              "Device #{device_number}: friendly name info read failed: #{inspect(reason)}"
            )

            {:error, reason}
        end

      error ->
        Logger.info(
          "Device #{device_number}: feature index lookup failed for friendly name: #{inspect(error)}"
        )

        error
    end
  end

  defp fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length) do
    alias LogitechReceiver.HID

    Logger.info(
      "Device #{device_number}: fetching #{name_length} bytes of HID++ 2.0 name from feature index #{feature_index}"
    )

    name =
      Enum.reduce_while(Stream.iterate(0, &(&1 + 16)), <<>>, fn offset, acc ->
        if byte_size(acc) >= name_length do
          {:halt, acc}
        else
          case HID.read_hidpp20_index(
                 receiver_path,
                 device_number,
                 feature_index,
                 0x10,
                 <<offset>>
               ) do
            {:ok, fragment} when byte_size(fragment) > 0 ->
              Logger.debug(
                "Device #{device_number}: name fragment offset=#{offset} size=#{byte_size(fragment)}"
              )

              {:cont, acc <> fragment}

            {:error, reason} ->
              Logger.info(
                "Device #{device_number}: name fragment fetch error at offset #{offset}: #{inspect(reason)}"
              )

              {:halt, acc}

            _other ->
              {:halt, acc}
          end
        end
      end)

    Logger.info(
      "Device #{device_number}: total name bytes fetched: #{byte_size(name)} (expected: #{name_length})"
    )

    if byte_size(name) >= name_length do
      trimmed = :binary.part(name, 0, name_length) |> String.trim()
      Logger.info("Device #{device_number}: trimmed name: '#{trimmed}'")

      if trimmed == "" do
        Logger.info("Device #{device_number}: HID++ 2.0 name empty after trimming")
        {:error, :blank_name}
      else
        {:ok, trimmed}
      end
    else
      Logger.info(
        "Device #{device_number}: incomplete name (got #{byte_size(name)}/#{name_length} bytes)"
      )

      {:error, :incomplete_name}
    end
  end

  defp find_feature_index(receiver_path, device_number, target_feature_id) do
    alias LogitechReceiver.HID

    # Try ROOT feature (0x0000) first
    case HID.read_hidpp20_index(
           receiver_path,
           device_number,
           0x00,
           0x00,
           <<target_feature_id::16-big>>
         ) do
      {:ok, <<idx, _flags, _version, _rest::binary>>} when idx > 0 ->
        Logger.debug(
          "Device #{device_number}: ROOT found feature 0x#{Integer.to_string(target_feature_id, 16)} at index #{idx}"
        )

        {:ok, idx}

      _ ->
        Logger.debug("Device #{device_number}: ROOT lookup failed, trying Feature Set scan")
        scan_feature_set(receiver_path, device_number, target_feature_id)
    end
  end

  defp scan_feature_set(receiver_path, device_number, target_feature_id) do
    alias LogitechReceiver.HID

    # Try common Feature Set indices
    Enum.find_value([0x01, 0x00], fn feature_set_index ->
      Enum.find_value(0..14, fn slot ->
        case HID.read_hidpp20_index(
               receiver_path,
               device_number,
               feature_set_index,
               0x10,
               <<slot>>
             ) do
          {:ok, <<hi, lo, _rest::binary>>} ->
            feature_id_be = hi <<< 8 ||| lo
            feature_id_le = lo <<< 8 ||| hi

            cond do
              feature_id_be == target_feature_id -> slot
              feature_id_le == target_feature_id -> slot
              true -> nil
            end

          _ ->
            nil
        end
      end)
    end)
    |> case do
      nil -> {:error, :feature_not_found}
      idx -> {:ok, idx}
    end
  end

  defp parse_device_type(type_byte) do
    case type_byte &&& 0x0F do
      0x01 -> :keyboard
      0x02 -> :mouse
      0x03 -> :numpad
      0x04 -> :presenter
      0x08 -> :trackball
      0x09 -> :touchpad
      _ -> :unknown
    end
  end
end
