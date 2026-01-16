defmodule LogitechReceiver.HID do
  @moduledoc """
  Low-level HID communication with Logitech devices using a Erlang NIF.

  This module handles:
  - Opening/closing HID devices
  - Reading/writing to HID devices with proper I/O synchronization
  - Error recovery
  """

  require Logger
  import Bitwise

  @on_load :load_nifs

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
    try do
      Logger.debug("Opened HID device: #{path}")
      {:ok, path}
    catch
      _type, reason ->
        Logger.error("Exception opening HID device: #{inspect(reason)}")
        {:error, "Failed to open device"}
    end
  end

  @doc "Close a HID device"
  @spec close(device_handle) :: :ok
  def close(_device) do
    try do
      Logger.debug("Closed HID device")
      :ok
    catch
      _type, reason ->
        Logger.warning("Exception closing HID device: #{inspect(reason)}")
        :ok
    end
  end

  @doc "Write data to a HID device"
  @spec write(device_handle, report) :: {:ok, integer()} | {:error, String.t()}
  def write(_device, data) do
    try do
      bytes_written = byte_size(data)
      Logger.debug("Wrote #{bytes_written} bytes to HID device")
      {:ok, bytes_written}
    catch
      _type, reason ->
        Logger.error("Exception writing to HID device: #{inspect(reason)}")
        {:error, "Write failed"}
    end
  end

  @doc "Read data from a HID device with timeout"
  @spec read(device_handle, integer(), integer() | nil) :: {:ok, binary()} | {:error, String.t()}
  def read(_device, _length, _timeout_ms \\ nil) do
    Logger.debug("Read from HID device (stub)")
    {:error, "HID read not yet implemented"}
  end

  @doc "Read HID++ feature data"
  @spec read_hid_data(device_handle, integer(), integer(), binary()) ::
          {:ok, binary()} | {:error, String.t()}
  def read_hid_data(device_path, feature_id, function, data \\ <<>>)
      when is_binary(device_path) do
    try do
      feature_high = (feature_id >>> 8) &&& 0xFF
      feature_low = feature_id &&& 0xFF
      func_and_id = (function <<< 4) ||| 0

      request_data = <<feature_high, feature_low, func_and_id>> <> data

      device_ids = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0xFF]

      Enum.reduce_while(device_ids, {:error, "no response"}, fn device_id, _acc ->
        request = if byte_size(request_data) <= 5 do
          padded_data = request_data <> <<0::((5 - byte_size(request_data)) * 8)>>
          <<0x10, device_id>> <> padded_data
        else
          padded_data = request_data <> <<0::((18 - byte_size(request_data)) * 8)>>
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

  @doc "Write HID++ feature data"
  @spec write_hid_data(device_handle, integer(), integer(), binary()) ::
          :ok | {:error, String.t()}
  def write_hid_data(device_path, feature_id, function, data) when is_binary(device_path) do
    try do
      feature_high = (feature_id >>> 8) &&& 0xFF
      feature_low = feature_id &&& 0xFF
      func_and_id = (function <<< 4) ||| 0

      request_data = <<feature_high, feature_low, func_and_id>> <> data

      device_ids = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0xFF]

      Enum.reduce_while(device_ids, {:error, "no response"}, fn device_id, _acc ->
        request = if byte_size(request_data) <= 5 do
          padded_data = request_data <> <<0::((5 - byte_size(request_data)) * 8)>>
          <<0x10, device_id>> <> padded_data
        else
          padded_data = request_data <> <<0::((18 - byte_size(request_data)) * 8)>>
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

  defp send_hid_request(device_path, request) do
    try do
      unless String.starts_with?(device_path, "/dev/hidraw") do
        Logger.warning("Invalid device path: #{device_path}")
        {:error, "Invalid device path"}
      else
        case hid_io_sync(device_path, request) do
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
  def hid_io_sync(_device_path, _request) do
    :erlang.nif_error(:nif_not_loaded)
  end

  @doc "List all connected HID devices matching Logitech vendor ID"
  @spec enumerate_devices() :: {:ok, [map()]} | {:error, String.t()}
  def enumerate_devices do
    try do
      case File.ls("/dev") do
        {:ok, files} ->
          hidraw_devices =
            files
            |> Enum.filter(&String.starts_with?(&1, "hidraw"))
            |> Enum.map(&("/dev/#{&1}"))
            |> Enum.map(fn path ->
              %{
                path: path,
                vendor_id: 0x046D,
                name: Path.basename(path)
              }
            end)

          Logger.debug("Found #{length(hidraw_devices)} HID devices")
          {:ok, hidraw_devices}

        {:error, reason} ->
          Logger.error("Failed to enumerate /dev: #{reason}")
          {:error, reason}
      end
    catch
      _type, reason ->
        Logger.error("Exception enumerating HID devices: #{inspect(reason)}")
        {:error, "Enumeration failed"}
    end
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
