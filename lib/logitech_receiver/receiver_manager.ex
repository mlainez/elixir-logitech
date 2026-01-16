defmodule LogitechReceiver.ReceiverManager do
  @moduledoc """
  Manages discovery and lifecycle of Logitech receivers.

  Automatically discovers connected receivers and provides access
  to paired devices through each receiver.
  """

  use GenServer
  require Logger
  import Bitwise
  alias LogitechReceiver.Receiver

  defmodule State do
    defstruct [
      :receivers,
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

    # Create registry for receiver processes
    {:ok, _} = Registry.start_link(keys: :unique, name: LogitechReceiver.Registry)

    state = %State{
      receivers: %{},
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
    receivers_list =
      state.receivers
      |> Enum.map(fn {path, _pid} ->
        case Receiver.get_info(path) do
          {:ok, info} -> info
          {:error, _} -> nil
        end
      end)
      |> Enum.filter(&(&1 != nil))
      |> Enum.sort_by(& &1.path)

    {:reply, {:ok, receivers_list}, state}
  end

  def handle_call({:get_receiver, receiver_path}, _from, state) do
    case Map.get(state.receivers, receiver_path) do
      nil -> {:reply, {:error, "Receiver not found"}, state}
      pid -> {:reply, {:ok, pid}, state}
    end
  end

  def handle_call(:refresh_receivers, _from, state) do
    new_state = discover_receivers(state)
    {:reply, :ok, new_state}
  end

  def handle_call({:list_paired_devices, receiver_path}, _from, state) do
    result = enumerate_paired_devices(receiver_path)
    {:reply, result, state}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp discover_receivers(state) do
    Logger.debug("Scanning for receivers...")

    case LogitechReceiver.HID.enumerate_devices() do
      {:ok, devices} ->
        # Start or verify receiver processes
        new_receivers =
          Enum.reduce(devices, state.receivers, fn device, acc ->
            path = device.path

            # Only start if not already running
            if Map.has_key?(acc, path) do
              acc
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
                      Map.put(acc, path, pid)

                    {:error, reason} ->
                      Logger.warning("Failed to start receiver #{path}: #{inspect(reason)}")
                      LogitechReceiver.HID.close(handle)
                      acc
                  end

                {:error, reason} ->
                  Logger.warning("Failed to open receiver #{path}: #{inspect(reason)}")
                  acc
              end
            end
          end)

        %{state | receivers: new_receivers}

      {:error, reason} ->
        Logger.error("Receiver enumeration failed: #{inspect(reason)}")
        state
    end
  end

  defp enumerate_paired_devices(receiver_path) do
    alias LogitechReceiver.{HID, HIDpp}

    # Detect receiver type (Unifying vs Bolt)
    receiver_type = detect_receiver_type(receiver_path)
    Logger.info("Detected receiver type: #{receiver_type}")

    # First, read register 0x02 to get connection count
    case HID.read_register(receiver_path, HIDpp.register_receiver_connection()) do
      {:ok, response} when byte_size(response) >= 2 ->
        # Log the raw response to understand the format
        response_hex = response |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
        Logger.info("Raw register 0x02 response: [#{response_hex}]")

        # The response format from HID++ 1.0 register read is:
        # [report_id, device_id, register_hi, register_lo, param0, param1, param2]
        # For register 0x02 (RECEIVER_CONNECTION):
        # param1 should be the connection count
        case response do
          <<_report_id, _device_id, _reg_hi, _reg_lo, _param0, connection_count, _rest::binary>> ->
            Logger.info("Receiver has #{connection_count} paired device(s)")

            # Query only the actual number of paired devices instead of all 6 slots
            devices =
              if connection_count > 0 do
                1..connection_count
                |> Enum.map(fn device_number ->
                  get_device_pairing_info(receiver_path, device_number, receiver_type)
                end)
                |> Enum.filter(&(&1 != nil))
              else
                []
              end

            {:ok, devices}

          _ ->
            Logger.warning("Unexpected response format for register 0x02: #{byte_size(response)} bytes")
            {:error, "Unexpected response format"}
        end

      {:error, reason} ->
        Logger.warning("Failed to read receiver connection count: #{inspect(reason)}")
        {:error, "Failed to query receiver: #{reason}"}

      _ ->
        {:error, "Invalid response from receiver"}
    end
  end

  defp detect_receiver_type(receiver_path) do
    alias LogitechReceiver.{HID, HIDpp}

    # Try to read Bolt unique ID register (0x2FB)
    # If it succeeds with a long message (0x11), it's a Bolt receiver
    # If it returns an error (0x8F), it's a Unifying receiver
    result = HID.read_register(receiver_path, HIDpp.register_bolt_unique_id(), 0x00)

    Logger.info("Bolt detection register 0x2FB result: #{inspect(result)}")

    case result do
      {:ok, <<0x11, _rest::binary>> = response} ->
        # Got a long message response, it's a Bolt receiver
        response_hex = response |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
        Logger.info("Detected Bolt receiver (register 0x2FB responded): [#{response_hex}]")
        :bolt

      {:ok, <<0x10, _device_id, 0x8F, _rest::binary>> = response} ->
        # Got an error response (0x8F), it's a Unifying receiver
        response_hex = response |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
        Logger.info("Detected Unifying receiver (register 0x2FB returned error): [#{response_hex}]")
        :unifying

      other ->
        # Default to Unifying if we can't determine
        Logger.info("Could not determine receiver type (got: #{inspect(other)}), defaulting to Unifying")
        :unifying
    end
  end

  defp get_device_pairing_info(receiver_path, device_number, receiver_type) do
    alias LogitechReceiver.{HID, HIDpp}

    # Use appropriate registers based on receiver type
    {register, sub_offset, index_offset} =
      case receiver_type do
        :bolt ->
          # Bolt receivers use RECEIVER_INFO register (0x2B5) with Bolt sub-registers
          # Note: Bolt uses + n (not + n - 1) for device numbering
          {HIDpp.register_receiver_info(), HIDpp.sub_register_bolt_pairing_info(), 0}

        :unifying ->
          # Unifying receivers use RECEIVER_INFO register (0x2B5)
          # Unifying uses + (n - 1) for device numbering
          {HIDpp.register_receiver_info(), HIDpp.sub_register_pairing_info(), -1}
      end

    # Read pairing information from register
    # Device numbering: Unifying uses 1-6 (sub = offset + n - 1), Bolt uses 1-6 (sub = offset + n)
    sub_register = sub_offset + device_number + index_offset

    Logger.info(
      "Querying device #{device_number} pairing info (register 0x#{Integer.to_string(register, 16)}, sub 0x#{Integer.to_string(sub_register, 16)})"
    )

    case HID.read_register(receiver_path, register, sub_register) do
      {:ok, response} when byte_size(response) >= 7 ->
        # Log raw response
        response_hex = response |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
        Logger.info("Device #{device_number} pairing info response: [#{response_hex}]")

        # Parse pairing info response
        # Response format: [report_id, device_id, register_hi, register_lo, sub_register, param0, param1, ...]
        # Note: For register reads, the sub-register is echoed back as the first data byte
        # Format differs between Unifying and Bolt:
        # Unifying params (after sub_register): [default_report, wpid_hi, wpid_lo, res1, res2, device_type, ...]
        # Bolt params (after sub_register): [kind, wpid_lo, wpid_hi, serial[0..3], ...]
        case {receiver_type, response} do
          {:bolt, <<0x11, _device_id, _reg_hi, _reg_lo, _sub, kind, wpid_lo, wpid_hi, _serial::binary-size(4), _rest::binary>>} ->
            # Bolt format: WPID bytes are swapped (lo, hi instead of hi, lo)
            wpid = :binary.decode_unsigned(<<wpid_hi, wpid_lo>>, :big)
            device_type = kind &&& 0x0F

            Logger.info("Device #{device_number} WPID: 0x#{Integer.to_string(wpid, 16)}, type: 0x#{Integer.to_string(device_type, 16)}")

            if wpid == 0 or wpid == 0xFFFF do
              Logger.info("Device #{device_number}: empty slot (wpid=0x#{Integer.to_string(wpid, 16)})")
              nil
            else
              device_name = get_device_name(receiver_path, device_number, receiver_type, wpid)

              %{
                index: device_number,
                wpid: String.pad_leading(Integer.to_string(wpid, 16), 4, "0") |> String.upcase(),
                device_type: parse_device_type(device_type),
                name: device_name
              }
            end

          {:unifying, <<0x11, _device_id, _reg_hi, _reg_lo, _sub, _default_report, wpid_hi, wpid_lo, _res1, _res2, _res3, device_type, _rest::binary>>} ->
            # Unifying format: standard WPID byte order
            wpid = :binary.decode_unsigned(<<wpid_hi, wpid_lo>>, :big)

            Logger.info("Device #{device_number} WPID: 0x#{Integer.to_string(wpid, 16)}, type: 0x#{Integer.to_string(device_type, 16)}")

            if wpid == 0 or wpid == 0xFFFF do
              # No device in this slot
              Logger.info("Device #{device_number}: empty slot (wpid=0x#{Integer.to_string(wpid, 16)})")
              nil
            else
              device_name = get_device_name(receiver_path, device_number, receiver_type, wpid)

              %{
                index: device_number,
                wpid: String.pad_leading(Integer.to_string(wpid, 16), 4, "0") |> String.upcase(),
                device_type: parse_device_type(device_type),
                name: device_name
              }
            end

          _ ->
            Logger.info("Device #{device_number}: unexpected response format (#{byte_size(response)} bytes)")
            nil
        end

      {:ok, response} ->
        Logger.info("Device #{device_number + 1}: response too short (#{byte_size(response)} bytes)")
        nil

      {:error, reason} ->
        # Device slot is likely empty
        Logger.info("Device #{device_number}: no pairing info (#{inspect(reason)})")
        nil

      _ ->
        Logger.info("Device #{device_number + 1}: unexpected response type")
        nil
    end
  end

  defp get_device_name(receiver_path, device_number, receiver_type, wpid) do
    alias LogitechReceiver.{HID, HIDpp}

    # Try HID++ 1.0 register first for both Bolt and Unifying (fastest)
    {register, sub_offset, index_offset} =
      case receiver_type do
        :bolt ->
          {HIDpp.register_receiver_info(), HIDpp.sub_register_bolt_device_name(), 0}

        :unifying ->
          {HIDpp.register_receiver_info(), HIDpp.sub_register_device_name(), -1}
      end

    sub_register = sub_offset + device_number + index_offset

    case HID.read_register(receiver_path, register, sub_register) do
      {:ok, response} when byte_size(response) >= 4 ->
        case response do
          <<_report_id, _device_id, _reg_hi, _reg_lo, _sub, name_length, name_data::binary>>
            when name_length > 0 and name_length <= byte_size(name_data) ->
            <<name_bytes::binary-size(name_length), _rest::binary>> = name_data

            # Validate that it's valid UTF-8 before using it
            case String.valid?(name_bytes) do
              true ->
                trimmed = String.trim(name_bytes)
                if trimmed != "" and String.printable?(trimmed) do
                  Logger.debug("Device #{device_number}: got name via HID++ 1.0: '#{trimmed}'")
                  trimmed
                else
                  Logger.debug("Device #{device_number}: HID++ 1.0 name empty or non-printable")
                  try_bolt_hidpp20_name(receiver_path, device_number, receiver_type, wpid)
                end

              false ->
                Logger.debug("Device #{device_number}: HID++ 1.0 returned invalid UTF-8: #{inspect(name_bytes)}")
                try_bolt_hidpp20_name(receiver_path, device_number, receiver_type, wpid)
            end

          _ ->
            try_bolt_hidpp20_name(receiver_path, device_number, receiver_type, wpid)
        end

      _ ->
        try_bolt_hidpp20_name(receiver_path, device_number, receiver_type, wpid)
    end
  end

  # Try HID++ 2.0 methods for Bolt devices (slower, fallback)
  defp try_bolt_hidpp20_name(receiver_path, device_number, receiver_type, wpid) do
    case receiver_type do
      :bolt ->
        # For Bolt, try HID++ 2.0 as fallback with retry
        name = retry_get_name(fn ->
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
        end, 2)

        case name do
          {:ok, n} -> n
          _ -> fallback_name_by_wpid(wpid)
        end

      _ ->
        fallback_name_by_wpid(wpid)
    end
  end

  # Retry function for name retrieval with small delays
  defp retry_get_name(fun, retries) when retries > 0 do
    case fun.() do
      {:ok, _} = success ->
        success

      _error ->
        Logger.debug("Name retrieval failed, retrying (#{retries} left)...")
        Process.sleep(50)  # Small delay before retry
        retry_get_name(fun, retries - 1)
    end
  end

  defp retry_get_name(fun, 0) do
    fun.()
  end

  defp fallback_name_by_wpid(_), do: "Unknown Device"

  # Attempt HID++ 2.0 DEVICE_NAME (feature 0x0005) for Bolt devices
  defp get_device_name_hidpp20(receiver_path, device_number) do
    alias LogitechReceiver.{HID, HIDpp}

    with {:ok, feature_index} <- find_feature_index(receiver_path, device_number, HIDpp.feature_device_name()) do
      Logger.info("Device #{device_number}: attempting HID++ 2.0 DEVICE_NAME read at feature index #{feature_index}")

      case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x00) do
        {:ok, name_info} ->
          Logger.info("Device #{device_number}: DEVICE_NAME info response: [#{Base.encode16(name_info)}]")

          case name_info do
            <<name_length, _max_length, _rest::binary>> when name_length > 0 ->
              Logger.info("Device #{device_number}: name_length=#{name_length}")

              # Try function 0x01 to get the complete name (or name part)
              Logger.info("Device #{device_number}: trying function 0x01 to fetch name")

              case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x01) do
                {:ok, name_data} ->
                  Logger.info("Device #{device_number}: function 0x01 response (#{byte_size(name_data)} bytes): [#{Base.encode16(name_data)}]")

                  # Trim null bytes and whitespace
                  trimmed = name_data
                    |> String.trim(<<0>>)
                    |> String.trim()

                  if trimmed == "" do
                    Logger.info("Device #{device_number}: function 0x01 returned empty after trim")
                    # Fall back to function 0x10 with offset
                    fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length)
                  else
                    Logger.info("Device #{device_number}: function 0x01 name: '#{trimmed}'")
                    {:ok, trimmed}
                  end

                {:error, reason} ->
                  Logger.info("Device #{device_number}: function 0x01 failed: #{inspect(reason)}, trying offset-based")
                  fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length)
              end

            <<0>> ->
              Logger.info("Device #{device_number}: name_length=0")
              {:error, :zero_length}

            other ->
              Logger.info("Device #{device_number}: unexpected name info format: [#{Base.encode16(other)}]")
              {:error, :bad_name_info}
          end

        {:error, reason} ->
          Logger.info("Device #{device_number}: HID++ 2.0 name info read failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      {:error, reason} ->
        Logger.info("Device #{device_number}: feature index lookup failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp get_device_friendly_name_hidpp20(receiver_path, device_number) do
    alias LogitechReceiver.{HID, HIDpp}

    with {:ok, feature_index} <- find_feature_index(receiver_path, device_number, HIDpp.feature_device_friendly_name()) do
      Logger.info("Device #{device_number}: attempting HID++ 2.0 DEVICE_FRIENDLY_NAME read at feature index #{feature_index}")

      case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x00) do
        {:ok, _info} ->
          # Try function 0x01 to get the friendly name directly
          Logger.info("Device #{device_number}: trying function 0x01 to fetch friendly name")

          case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x01) do
            {:ok, name_data} ->
              Logger.info("Device #{device_number}: friendly name function 0x01 response (#{byte_size(name_data)} bytes): [#{Base.encode16(name_data)}]")

              trimmed = name_data
                |> String.trim(<<0>>)
                |> String.trim()

              if trimmed == "" do
                Logger.info("Device #{device_number}: friendly name is empty")
                {:error, :no_friendly_name}
              else
                Logger.info("Device #{device_number}: friendly name: '#{trimmed}'")
                {:ok, trimmed}
              end

            {:error, reason} ->
              Logger.info("Device #{device_number}: friendly name function 0x01 failed: #{inspect(reason)}")
              {:error, reason}
          end

        {:error, reason} ->
          Logger.info("Device #{device_number}: friendly name info read failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      {:error, reason} ->
        Logger.info("Device #{device_number}: feature index lookup failed for friendly name: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp find_feature_index(receiver_path, device_number, target_feature_id) do
    alias LogitechReceiver.HID

    Logger.info("Device #{device_number}: locating feature 0x#{Integer.to_string(target_feature_id, 16)} via ROOT then Feature Set")

    with {:ok, <<idx, flags, version, _rest::binary>>} when idx > 0 <-
           HID.read_hidpp20_index(receiver_path, device_number, 0x00, 0x00, <<target_feature_id::16-big>>)
    do
      Logger.info(
        "Device #{device_number}: ROOT reported feature index=#{idx} flags=0x#{Integer.to_string(flags, 16)} version=#{version}"
      )

      {:ok, idx}
    else
      {:ok, root_resp} ->
        Logger.info("Device #{device_number}: ROOT lookup unexpected response #{inspect(root_resp)}")
        :fallback

      {:error, reason} ->
        Logger.info("Device #{device_number}: ROOT lookup failed #{inspect(reason)}")
        :fallback
    end
    |> case do
      {:ok, idx} ->
        {:ok, idx}

      :fallback ->
        Logger.info(
          "Device #{device_number}: probing Feature Set to locate feature 0x#{Integer.to_string(target_feature_id, 16)}"
        )

        candidates = [0x01, 0x00]

        idx =
          Enum.find_value(candidates, fn feature_set_index ->
            Logger.info(
              "Device #{device_number}: probing Feature Set index 0x#{Integer.to_string(feature_set_index, 16)}"
            )

            # Limit scan to first 15 slots instead of 30 for speed
            Enum.find_value(0..14, fn slot ->
              case HID.read_hidpp20_index(receiver_path, device_number, feature_set_index, 0x10, <<slot>>) do
                {:ok, <<hi, lo, rest::binary>>} ->
                  feature_id_be = (hi <<< 8) ||| lo
                  feature_id_le = (lo <<< 8) ||| hi
                  Logger.info(
                    "Device #{device_number}: feature slot #{slot} => id_be=0x#{Integer.to_string(feature_id_be, 16)} id_le=0x#{Integer.to_string(feature_id_le, 16)} raw=[#{Base.encode16(<<hi, lo, rest::binary>>)}]"
                  )

                  cond do
                    feature_id_be == target_feature_id -> slot
                    feature_id_le == target_feature_id -> slot
                    true -> nil
                  end

                {:error, reason} ->
                  Logger.info("Device #{device_number}: feature slot #{slot} error #{inspect(reason)}")
                  nil

                other ->
                  Logger.info("Device #{device_number}: feature slot #{slot} unexpected #{inspect(other)}")
                  nil
              end
            end)
          end)

        case idx do
          nil -> {:error, :feature_not_found}
          value -> {:ok, value}
        end
    end
  end

  defp fetch_hidpp20_name(receiver_path, device_number, feature_index, name_length) do
    alias LogitechReceiver.HID

    Logger.info("Device #{device_number}: fetching #{name_length} bytes of HID++ 2.0 name from feature index #{feature_index}")

    name =
      Enum.reduce_while(Stream.iterate(0, &(&1 + 16)), <<>>, fn offset, acc ->
        if byte_size(acc) >= name_length do
          {:halt, acc}
        else
          case HID.read_hidpp20_index(receiver_path, device_number, feature_index, 0x10, <<offset>>) do
            {:ok, fragment} when byte_size(fragment) > 0 ->
              Logger.debug(
                "Device #{device_number}: name fragment offset=#{offset} size=#{byte_size(fragment)} data=[#{Base.encode16(fragment)}]"
              )
              {:cont, acc <> fragment}

            {:error, reason} ->
              Logger.info("Device #{device_number}: name fragment fetch error at offset #{offset}: #{inspect(reason)}")
              {:halt, acc}

            other ->
              Logger.info("Device #{device_number}: unexpected name fragment response at offset #{offset}: #{inspect(other)}")
              {:halt, acc}
          end
        end
      end)

    Logger.info("Device #{device_number}: total name bytes fetched: #{byte_size(name)} (expected: #{name_length})")

    if byte_size(name) >= name_length do
      trimmed = :binary.part(name, 0, name_length) |> String.trim()
      Logger.info("Device #{device_number}: trimmed name: '#{trimmed}'")

      if trimmed == "" do
        Logger.info("Device #{device_number}: HID++ 2.0 name empty after trimming (raw bytes: [#{Base.encode16(:binary.part(name, 0, name_length))}])")
        {:error, :blank_name}
      else
        {:ok, trimmed}
      end
    else
      Logger.info("Device #{device_number}: incomplete name (got #{byte_size(name)}/#{name_length} bytes)")
      {:error, :incomplete_name}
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
