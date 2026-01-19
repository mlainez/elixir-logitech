defmodule LogitechReceiver.HID do
  @moduledoc """
  Low-level HID communication with Logitech devices using a Erlang NIF.

  This module handles:
  - Opening/closing HID devices
  - Reading/writing to HID devices with proper I/O synchronization
  - Error recovery

  The actual HID operations are delegated to a backend module (configurable for testing).
  """

  require Logger
  import Bitwise

  @on_load :load_nifs

  # Get the backend module from application config, default to SystemBackend
  defp backend do
    Application.get_env(:logitech_receiver, :hid_backend, LogitechReceiver.HID.SystemBackend)
  end

  def load_nifs do
    nif_path = :filename.join(:code.priv_dir(:logitech_receiver), ~c"hid_nif")

    case :erlang.load_nif(nif_path, 0) do
      :ok ->
        Logger.debug("HID NIF loaded successfully")
        :ok

      {:error, {:load_failed, reason}} ->
        Logger.warning("Failed to load HID NIF: #{reason}, falling back to stub")
        :ok

      error ->
        Logger.warning("Error loading HID NIF: #{inspect(error)}")
        :ok
    end
  end

  @type device_handle :: any()
  @type hid_path :: String.t()
  @type report :: binary()

  @doc "Open a HID device at the given path"
  @spec open(hid_path) :: {:ok, device_handle} | {:error, String.t()}
  def open(path) do
    backend().open(path)
  end

  @doc "Close a HID device"
  @spec close(device_handle) :: :ok
  def close(device) do
    backend().close(device)
  end

  @doc """
  Write HID request without reading response (like Solaar's write())

  This is the actual NIF function - kept as hid_write_nif to avoid conflicts.
  Use backend().hid_write() for the implementation that can be mocked.
  """
  def hid_write_nif(_path, _request) do
    :erlang.nif_error(:nif_not_loaded)
  end

  @doc """
  Read one HID response with timeout (like Solaar's _read())
  Returns :nil on timeout, {:ok, binary} on success

  This is the actual NIF function - kept as hid_read_nif to avoid conflicts.
  Use backend().hid_read() for the implementation that can be mocked.
  """
  def hid_read_nif(_path, _timeout_ms) do
    :erlang.nif_error(:nif_not_loaded)
  end

  # Public wrappers that use the backend
  @doc """
  Write data to HID device using the configured backend.
  """
  def hid_write(path, request) do
    backend().hid_write(path, request)
  end

  @doc """
  Read from HID device using the configured backend.
  Returns nil on timeout, {:ok, binary} on success.
  """
  def hid_read(path, timeout_ms) do
    backend().hid_read(path, timeout_ms)
  end

  @doc """
  Clear the input buffer by reading all pending data with 0 timeout (non-blocking).
  Used before pings to ensure we don't read stale data from the device.
  Like Solaar's _read_input_buffer()

  Important: While clearing, this preserves and processes relevant HID++ messages
  (0x10, 0x11, 0x20, 0x21) through the optional notification_callback, while
  discarding irrelevant data like raw mouse movements. This prevents losing
  important connection status notifications during buffer clearing.
  """
  def clear_input_buffer(device_path, notification_callback \\ nil) do
    clear_buffer_loop(device_path, notification_callback)
  end

  defp clear_buffer_loop(device_path, notification_callback) do
    case hid_read(device_path, 0) do
      nil ->
        # No more data in buffer
        :ok

      {:ok, data} ->
        # Check if this is a relevant HID++ or DJ message
        if is_relevant_message?(data) and notification_callback do
          # Preserve this message by forwarding it to the notification handler
          try do
            notification_callback.(data)
          rescue
            e ->
              Logger.warning("Error in notification callback during buffer clear: #{inspect(e)}")
          end
        end

        # Continue clearing buffer
        clear_buffer_loop(device_path, notification_callback)

      {:error, _reason} ->
        # Error reading (probably timeout), stop clearing
        :ok
    end
  end

  @doc """
  Check if a HID message is relevant (HID++ or DJ protocol message).
  Matches Solaar's _is_relevant_message() function.

  Filters messages by report ID and validates message length:
  - 0x10: HID++ short message (7 bytes)
  - 0x11: HID++ long message (20 bytes)
  - 0x20: DJ message (15 bytes)
  - 0x21: Extended message (32 bytes)

  Returns false for raw mouse/keyboard HID reports and invalid messages.
  """
  def is_relevant_message?(data) when is_binary(data) do
    # Report ID to expected message length mapping
    report_lengths = %{
      # HIDPP_SHORT_MESSAGE_ID
      0x10 => 7,
      # HIDPP_LONG_MESSAGE_ID
      0x11 => 20,
      # DJ_MESSAGE_ID
      0x20 => 15,
      # Extended message
      0x21 => 32
    }

    case data do
      <<report_id, _rest::binary>> ->
        expected_length = Map.get(report_lengths, report_id)

        if expected_length != nil do
          actual_length = byte_size(data)

          if actual_length == expected_length do
            true
          else
            Logger.warning(
              "Unexpected message size: report_id 0x#{Integer.to_string(report_id, 16)} " <>
                "expected #{expected_length} bytes, got #{actual_length} bytes"
            )

            false
          end
        else
          # Not a relevant report ID (e.g., raw mouse/keyboard data)
          false
        end

      _ ->
        false
    end
  end

  def is_relevant_message?(_), do: false

  @doc """
  Validates that a device path is a valid HID device path.
  Accepts both real paths (/dev/hidraw*) and mock paths (/mock/hidraw*) for testing.
  """
  def valid_device_path?(device_path) do
    String.starts_with?(device_path, "/dev/hidraw") or
      String.starts_with?(device_path, "/mock/hidraw")
  end

  @doc "Read HID++ feature data"
  @spec read_hid_data(device_handle, integer(), integer(), binary()) ::
          {:ok, binary()} | {:error, String.t()}
  def read_hid_data(device_path, feature_id, function, data \\ <<>>)
      when is_binary(device_path) do
    try do
      feature_high = feature_id >>> 8 &&& 0xFF
      feature_low = feature_id &&& 0xFF
      sw_id = next_sw_id()
      func_and_id = function <<< 4 ||| sw_id

      request_data = <<feature_high, feature_low, func_and_id>> <> data

      device_ids = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0xFF]

      Enum.reduce_while(device_ids, {:error, "no response"}, fn device_id, _acc ->
        request =
          if byte_size(request_data) <= 5 do
            padded_data = request_data <> <<0::(5-byte_size(request_data))*8>>
            <<0x10, device_id>> <> padded_data
          else
            padded_data = request_data <> <<0::(18-byte_size(request_data))*8>>
            <<0x11, device_id>> <> padded_data
          end

        Logger.debug(
          "HID++ read: feature=0x#{Integer.to_string(feature_id, 16)}, func=0x#{Integer.to_string(function, 16)}, size=#{byte_size(request)}, device_id=0x#{Integer.to_string(device_id, 16)}"
        )

        case send_hid_request(device_path, request) do
          {:ok, response} ->
            Logger.debug(
              "HID++ response: #{byte_size(response)} bytes (device_id=0x#{Integer.to_string(device_id, 16)})"
            )

            {:halt, {:ok, response}}

          error ->
            {:cont, error}
        end
      end)
    rescue
      e ->
        Logger.error("Exception in HID++ read: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  @doc "Read HID++ 2.0 data by feature index (short/long automatically)"
  @spec read_hidpp20_index(device_handle, integer(), integer(), integer(), binary()) ::
          {:ok, binary()}
          | {:error, {:hidpp_error, integer()} | :wrong_device | :invalid_response | String.t()}
  def read_hidpp20_index(device_path, device_id, feature_index, function, data \\ <<>>)
      when is_binary(device_path) and is_integer(device_id) and is_integer(feature_index) do
    try do
      sw_id = next_sw_id()
      func_and_id = function <<< 4 ||| sw_id
      request_data = <<feature_index &&& 0xFF, func_and_id>> <> data

      {report_id, padded} =
        if byte_size(request_data) <= 5 do
          padding = <<0::(5-byte_size(request_data))*8>>
          {0x10, request_data <> padding}
        else
          padding = <<0::(18-byte_size(request_data))*8>>
          {0x11, request_data <> padding}
        end

      request = <<report_id, device_id>> <> padded

      unless valid_device_path?(device_path) do
        Logger.warning("Invalid device path: #{device_path}")
        {:error, "Invalid device path"}
      else
        case hid_io_sync_with_retry(device_path, request, 3) do
          {:ok, response} ->
            case response do
              # Check for HID++ error response (0x8F in byte 2)
              <<_rep::8, _response_device::8, 0x8F, _sub_id::8, error_code::8, _rest::binary>> ->
                Logger.debug(
                  "Device #{device_id}: HID++ error response 0x#{Integer.to_string(error_code, 16)}"
                )

                {:error, {:hidpp_error, error_code}}

              # Strip HID++ 2.0 header: report_id, device_id, feature_index, func/sw_id
              <<_rep::8, response_device::8, ^feature_index::8, _func_sw::8, params::binary>>
              when response_device == device_id ->
                {:ok, params}

              # Wrong device_id in response - this is unexpected
              <<_rep::8, response_device::8, _rest::binary>> ->
                Logger.warning(
                  "Device #{device_id}: got response for device #{response_device} instead"
                )

                {:error, :wrong_device}

              # Response too short or invalid format
              _ ->
                Logger.warning("Device #{device_id}: invalid response format")
                {:error, :invalid_response}
            end

          error ->
            error
        end
      end
    rescue
      e ->
        Logger.error("Exception in HID++ 2.0 read: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  @doc """
  Write HID++ 2.0 data by feature index.

  Options:
  - no_reply: if true, does not wait for a response (used for host change)

  For host change operations, the device switches immediately and cannot reply,
  so no_reply must be set to true to avoid waiting for a response that will never come.
  """
  @spec write_hidpp20_index(device_handle, integer(), integer(), integer(), binary(), keyword()) ::
          :ok
          | {:ok, binary()}
          | {:error, {:hidpp_error, integer()} | :wrong_device | :invalid_response | String.t()}
  def write_hidpp20_index(
        device_path,
        device_id,
        feature_index,
        function,
        data \\ <<>>,
        opts \\ []
      )
      when is_binary(device_path) and is_integer(device_id) and is_integer(feature_index) do
    try do
      no_reply = Keyword.get(opts, :no_reply, false)
      sw_id = next_sw_id()
      func_and_id = function <<< 4 ||| sw_id
      request_data = <<feature_index &&& 0xFF, func_and_id>> <> data

      {report_id, padded} =
        if byte_size(request_data) <= 5 do
          padding = <<0::(5-byte_size(request_data))*8>>
          {0x10, request_data <> padding}
        else
          padding = <<0::(18-byte_size(request_data))*8>>
          {0x11, request_data <> padding}
        end

      request = <<report_id, device_id>> <> padded

      Logger.debug(
        "HID++ 2.0 write: device=0x#{Integer.to_string(device_id, 16)}, " <>
          "feature_idx=0x#{Integer.to_string(feature_index, 16)}, " <>
          "func=0x#{Integer.to_string(function, 16)}, no_reply=#{no_reply}"
      )

      unless valid_device_path?(device_path) do
        Logger.warning("Invalid device path: #{device_path}")
        {:error, "Invalid device path"}
      else
        if no_reply do
          # For no_reply commands (like host change), just write and return success
          # The device will not send a response because it switches immediately
          # Convert binary to list for hid_write NIF
          request_list = :binary.bin_to_list(request)

          case hid_write(device_path, request_list) do
            {:ok, _bytes_written} ->
              Logger.debug("HID++ 2.0 write (no_reply) successful")
              :ok

            :ok ->
              # hid_write might return :ok without tuple
              Logger.debug("HID++ 2.0 write (no_reply) successful")
              :ok

            error ->
              Logger.warning("HID++ 2.0 write (no_reply) failed: #{inspect(error)}")
              error
          end
        else
          # Normal write with response expected
          case hid_io_sync_with_retry(device_path, request, 3) do
            {:ok, response} ->
              case response do
                # Check for HID++ error response (0x8F in byte 2)
                <<_rep::8, _response_device::8, 0x8F, _sub_id::8, error_code::8, _rest::binary>> ->
                  Logger.debug(
                    "Device #{device_id}: HID++ error response 0x#{Integer.to_string(error_code, 16)}"
                  )

                  {:error, {:hidpp_error, error_code}}

                # Strip HID++ 2.0 header: report_id, device_id, feature_index, func/sw_id
                <<_rep::8, response_device::8, ^feature_index::8, _func_sw::8, params::binary>>
                when response_device == device_id ->
                  {:ok, params}

                # Wrong device_id in response
                <<_rep::8, response_device::8, _rest::binary>> ->
                  Logger.warning(
                    "Device #{device_id}: got response for device #{response_device} instead"
                  )

                  {:error, :wrong_device}

                # Response too short or invalid format
                _ ->
                  Logger.warning("Device #{device_id}: invalid response format")
                  {:error, :invalid_response}
              end

            error ->
              error
          end
        end
      end
    rescue
      e ->
        Logger.error("Exception in HID++ 2.0 write: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  @doc """
  Get the feature index for a given feature ID.

  Uses HID++ 2.0 ROOT feature (index 0x00) function 0x00 to query
  the feature index for any feature ID.

  Returns:
  - {:ok, feature_index} if feature is supported
  - {:error, :not_supported} if feature is not supported by device
  - {:error, reason} for other errors
  """
  @spec get_feature_index(device_handle, integer(), integer()) ::
          {:ok, integer()} | {:error, :not_supported | {:hidpp_error, integer()} | String.t()}
  def get_feature_index(device_path, device_id, feature_id)
      when is_binary(device_path) and is_integer(device_id) and is_integer(feature_id) do
    # ROOT feature is always at index 0x00
    # Function 0x00 of ROOT: GetFeature(featureId) -> featureIndex, featureType, featureVersion
    feature_id_high = feature_id >>> 8 &&& 0xFF
    feature_id_low = feature_id &&& 0xFF
    data = <<feature_id_high, feature_id_low>>

    Logger.debug(
      "Querying feature index for feature 0x#{Integer.to_string(feature_id, 16)} on device #{device_id}"
    )

    case read_hidpp20_index(device_path, device_id, 0x00, 0x00, data) do
      {:ok, <<feature_index::8, _feature_type::8, _feature_version::8, _rest::binary>>} ->
        Logger.debug(
          "Feature 0x#{Integer.to_string(feature_id, 16)} found at index 0x#{Integer.to_string(feature_index, 16)}"
        )

        {:ok, feature_index}

      {:error, {:hidpp_error, error_code}} ->
        # Error code 0x08 means feature not supported
        if error_code == 0x08 do
          Logger.debug(
            "Feature 0x#{Integer.to_string(feature_id, 16)} not supported by device #{device_id}"
          )

          {:error, :not_supported}
        else
          Logger.warning(
            "HID++ error 0x#{Integer.to_string(error_code, 16)} querying feature 0x#{Integer.to_string(feature_id, 16)}"
          )

          {:error, {:hidpp_error, error_code}}
        end

      {:error, reason} = error ->
        Logger.warning(
          "Failed to query feature index for 0x#{Integer.to_string(feature_id, 16)}: #{inspect(reason)}"
        )

        error
    end
  end

  @doc "Write HID++ feature data"
  @spec write_hid_data(device_handle, integer(), integer(), binary()) ::
          :ok | {:error, String.t()}
  def write_hid_data(device_path, feature_id, function, data) when is_binary(device_path) do
    try do
      feature_high = feature_id >>> 8 &&& 0xFF
      feature_low = feature_id &&& 0xFF
      sw_id = next_sw_id()
      func_and_id = function <<< 4 ||| sw_id

      request_data = <<feature_high, feature_low, func_and_id>> <> data

      device_ids = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0xFF]

      Enum.reduce_while(device_ids, {:error, "no response"}, fn device_id, _acc ->
        request =
          if byte_size(request_data) <= 5 do
            padded_data = request_data <> <<0::(5-byte_size(request_data))*8>>
            <<0x10, device_id>> <> padded_data
          else
            padded_data = request_data <> <<0::(18-byte_size(request_data))*8>>
            <<0x11, device_id>> <> padded_data
          end

        Logger.debug(
          "HID++ write: feature=0x#{Integer.to_string(feature_id, 16)}, func=0x#{Integer.to_string(function, 16)}, size=#{byte_size(request)}, device_id=0x#{Integer.to_string(device_id, 16)}"
        )

        case send_hid_request(device_path, request) do
          {:ok, _} = ok -> {:halt, ok}
          error -> {:cont, error}
        end
      end)
    rescue
      e ->
        Logger.error("Exception in HID++ write: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  @doc "Read HID++ 1.0 register (for device enumeration on receiver)"
  @spec read_register(device_handle, integer(), integer(), integer()) ::
          {:ok, binary()} | {:error, String.t()}
  def read_register(device_path, register, sub_register \\ 0x00, param \\ 0x00)
      when is_binary(device_path) do
    try do
      # HID++ 1.0 register read: use device 0xFF (receiver) for register access
      # Always use short message format (0x10) for register reads
      # Request ID format: 0x8100 | (register & 0x2FF) per Solaar
      # - Registers < 0x200 (bit 9 clear): expect short response (0x10)
      # - Registers >= 0x200 (bit 9 set): expect long response (0x11)
      request_id = 0x8100 ||| (register &&& 0x2FF)

      request_high = request_id >>> 8 &&& 0xFF
      request_low = request_id &&& 0xFF

      # Always use short message format (7 bytes)
      # For Bolt device names, param is 0x01
      request = <<0x10, 0xFF, request_high, request_low, sub_register, param, 0x00>>

      Logger.debug(
        "HID++ 1.0 register read: register=0x#{Integer.to_string(register, 16)}, sub=0x#{Integer.to_string(sub_register, 16)}, param=0x#{Integer.to_string(param, 16)}"
      )

      unless valid_device_path?(device_path) do
        Logger.warning("Invalid device path: #{device_path}")
        {:error, "Invalid device path"}
      else
        # Use hid_io_sync_with_retry with 3 retries to handle transient errors like EPIPE
        case hid_io_sync_with_retry(device_path, request, 3) do
          {:ok, response} ->
            Logger.debug("HID++ 1.0 register response: #{byte_size(response)} bytes")
            {:ok, response}

          error ->
            error
        end
      end
    rescue
      e ->
        Logger.error("Exception in HID++ 1.0 register read: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  defp send_hid_request(device_path, request) do
    try do
      unless valid_device_path?(device_path) do
        Logger.warning("Invalid device path: #{device_path}")
        {:error, "Invalid device path"}
      else
        case hid_io_sync_with_retry(device_path, request, 3) do
          {:ok, response} ->
            case response do
              # Strip HID++ header: report_id, device_id, feature_hi, feature_lo, func/sw_id
              <<_report_id::8, _dev_id::8, _f_hi::8, _f_lo::8, _func_sw::8, params::binary>> ->
                {:ok, params}

              _ ->
                {:ok, response}
            end

          error ->
            error
        end
      end
    rescue
      e ->
        Logger.error("Exception sending HID request: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  # NIF function - defined in C
  # Opens device, writes request, waits for response, closes device
  def hid_io_sync_nif(_device_path, _request, _timeout_ms) do
    :erlang.nif_error(:nif_not_loaded)
  end

  # Private wrapper that uses the backend
  defp hid_io_sync(device_path, request, timeout_ms) do
    backend().hid_io_sync(device_path, request, timeout_ms)
  end

  @doc """
  Write + read loop like Solaar's ping()
  Writes a request, then reads in a loop until finding a matching response or timeout.
  Optionally forwards non-matching relevant HID++ messages to a notification callback.
  """
  def hid_write_read_loop(
        device_path,
        request,
        expected_device,
        timeout_ms \\ 4000,
        notification_callback \\ nil
      ) do
    # 1. Write the request (like Solaar's write())
    # Convert binary to list for NIF
    request_list = if is_binary(request), do: :binary.bin_to_list(request), else: request

    case hid_write(device_path, request_list) do
      :ok ->
        # 2. Read loop (like Solaar's ping() loop)
        read_loop_until_match(
          device_path,
          expected_device,
          request,
          timeout_ms,
          System.monotonic_time(:millisecond),
          notification_callback
        )

      {:error, reason} = error ->
        Logger.warning("[hid] Write failed: #{inspect(reason)}")
        error
    end
  end

  defp read_loop_until_match(
         device_path,
         expected_device,
         request,
         total_timeout_ms,
         start_time,
         notification_callback
       ) do
    elapsed = System.monotonic_time(:millisecond) - start_time
    remaining = total_timeout_ms - elapsed

    if remaining <= 0 do
      {:error, "timeout"}
    else
      # Read one message with remaining timeout
      case hid_read(device_path, remaining) do
        nil ->
          # Timeout - no more data
          {:error, "timeout"}

        {:ok, response} when byte_size(response) >= 2 ->
          # Check if this response is for our device
          <<_report_id::8, response_device::8, _rest::binary>> = response

          if response_device == expected_device or response_device == 0xFF or
               response_device == bxor(expected_device, 0xFF) do
            # This might be our response - return it for validation
            {:ok, response}
          else
            # Not for us - if it's a relevant message, forward it to notification callback
            if is_relevant_message?(response) and notification_callback do
              try do
                notification_callback.(response)
              rescue
                e ->
                  Logger.warning("Error in notification callback during read loop: #{inspect(e)}")
              end
            end

            # Keep reading
            read_loop_until_match(
              device_path,
              expected_device,
              request,
              total_timeout_ms,
              start_time,
              notification_callback
            )
          end

        {:ok, _response} ->
          # Response too short, keep reading
          read_loop_until_match(
            device_path,
            expected_device,
            request,
            total_timeout_ms,
            start_time,
            notification_callback
          )

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc "Send a raw HID request with retry logic"
  def hid_io_sync_with_retry(device_path, request, retries \\ 0) do
    # Convert binary to list if needed
    request_list = if is_binary(request), do: :binary.bin_to_list(request), else: request

    Logger.debug("[hid_io] Sending request to #{device_path}: #{length(request_list)} bytes")

    case hid_io_sync(device_path, request_list, 4000) do
      {:error, reason} = error when retries > 0 ->
        # Retry on broken pipe or connection errors
        reason_str = to_string(reason)

        # Broken pipe is expected for non-receiver HID interfaces, so log at debug level
        log_level = if reason_str =~ "pipe", do: :debug, else: :warning

        Logger.log(
          log_level,
          "[hid_io] HID IO error on #{device_path}: #{inspect(reason)} (retries left: #{retries})"
        )

        if reason_str =~ "pipe" or reason_str =~ "connection" or reason_str =~ "EPIPE" do
          Logger.debug("[hid_io] Retrying after transient error...")
          # Small delay before retry
          Process.sleep(10)
          hid_io_sync_with_retry(device_path, request, retries - 1)
        else
          Logger.warning("[hid_io] Non-retryable error: #{inspect(reason)}")
          error
        end

      {:error, reason} = error ->
        # Final failure - Broken pipe is expected for non-receivers, log at debug
        log_level = if to_string(reason) =~ "pipe", do: :debug, else: :error

        Logger.log(
          log_level,
          "[hid_io] HID IO failed on #{device_path} after all retries: #{inspect(reason)}"
        )

        error

      {:ok, response} ->
        Logger.debug(
          "[hid_io] HID IO success on #{device_path}: #{byte_size(response)} bytes received"
        )

        {:ok, response}

      result ->
        result
    end
  end

  # Rotate HID++ software ID (0x02-0x0F) per request to match device expectations
  # and avoid collisions with notification SW IDs.
  @doc "Get next HID++ software ID for request sequencing (internal use)"
  def next_sw_id_for_ping do
    # Each PairedDevice process gets its own sw_id sequence
    current = Process.get(:ping_sw_id, 0x01)

    next =
      case current do
        0x0F -> 0x02
        value -> value + 1
      end

    Process.put(:ping_sw_id, next)
    next
  end

  defp next_sw_id do
    current = Process.get(:hid_sw_id, 0x01)

    next =
      case current do
        0x0F -> 0x02
        value -> value + 1
      end

    Process.put(:hid_sw_id, next)
    next
  end

  @doc "List all connected HID devices matching Logitech vendor ID"
  @spec enumerate_devices() :: {:ok, [map()]} | {:error, String.t()}
  def enumerate_devices do
    backend().enumerate_devices()
  end

  # Get device information from sysfs (vendor ID, product ID, device path)
  def get_device_info_from_sysfs(hidraw_path) do
    backend().get_device_info_from_sysfs(hidraw_path)
  end

  @doc "Get information about a device by path"
  @spec get_device_info(hid_path) :: {:ok, map()} | {:error, String.t()}
  def get_device_info(path) do
    case enumerate_devices() do
      {:ok, devices} ->
        case Enum.find(devices, &(Map.get(&1, :path) == path)) do
          nil ->
            {:error, "Device not found: #{path}"}

          device ->
            {:ok, device}
        end

      error ->
        error
    end
  end
end
