defmodule LogitechReceiver.HID.SystemBackend do
  @moduledoc """
  Real implementation of HID backend that uses actual NIF calls and file system access.
  This is used in production.
  """
  @behaviour LogitechReceiver.HID.Backend

  require Logger

  @impl true
  def hid_write(path, data) do
    LogitechReceiver.HID.hid_write_nif(path, data)
  end

  @impl true
  def hid_read(path, timeout_ms) do
    LogitechReceiver.HID.hid_read_nif(path, timeout_ms)
  end

  @impl true
  def hid_io_sync(path, request, timeout_ms) do
    LogitechReceiver.HID.hid_io_sync_nif(path, request, timeout_ms)
  end

  @impl true
  def enumerate_devices do
    try do
      case File.ls("/dev") do
        {:ok, files} ->
          hidraw_devices =
            files
            |> Enum.filter(&String.starts_with?(&1, "hidraw"))
            |> Enum.map(&"/dev/#{&1}")
            |> Enum.map(fn path ->
              device_info = get_device_info_from_sysfs(path)

              %{
                path: path,
                vendor_id: device_info.vendor_id,
                product_id: device_info.product_id,
                name: Path.basename(path),
                syspath: device_info.syspath
              }
            end)
            |> Enum.filter(fn device ->
              # Only keep Logitech devices (vendor ID 0x046D)
              device.vendor_id == 0x046D
            end)
            |> filter_duplicate_receivers()

          Logger.debug("Found #{length(hidraw_devices)} Logitech HID devices (after filtering)")
          {:ok, hidraw_devices}

        {:error, reason} ->
          Logger.error("Failed to enumerate /dev: #{reason}")
          {:error, reason}
      end
    rescue
      e ->
        Logger.error("Exception during device enumeration: #{inspect(e)}")
        {:error, inspect(e)}
    end
  end

  @impl true
  def get_device_info_from_sysfs(device_path) do
    # This is the actual implementation from HID module
    # Reads vendor_id, product_id, and syspath from sysfs
    device_name = Path.basename(device_path)

    # Find the device in /sys/class/hidraw/
    sys_class_path = "/sys/class/hidraw/#{device_name}"

    device_path_result =
      case File.read_link(sys_class_path) do
        {:ok, link_target} ->
          # Expand relative to the directory containing the symlink
          Path.expand(link_target, Path.dirname(sys_class_path))

        {:error, _} ->
          sys_class_path
      end

    # Navigate up to find the USB device with vendor/product IDs
    usb_device_path = find_usb_device_path(device_path_result)

    vendor_id = read_hex_file(Path.join(usb_device_path, "idVendor"))
    product_id = read_hex_file(Path.join(usb_device_path, "idProduct"))

    %{
      vendor_id: vendor_id,
      product_id: product_id,
      syspath: usb_device_path
    }
  end

  @impl true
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

  @impl true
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

  # Private helper functions

  defp filter_duplicate_receivers(devices) do
    # Group by syspath and select the HID++ control interface (typically :1.2)
    # Different hidraw interfaces serve different purposes - we need the control interface
    devices
    |> Enum.group_by(& &1.syspath)
    |> Enum.map(fn {_syspath, device_list} ->
      # Look for interface :1.2 (standard HID++ control interface)
      # If not found, fall back to the first device
      Enum.find(device_list, List.first(device_list), fn device ->
        # Check if the sysfs path contains the HID++ interface pattern
        # Format is like: /usb1/1-3/1-3:1.2/...
        device.path
        |> Path.basename()
        |> then(fn name ->
          case File.read_link("/sys/class/hidraw/#{name}") do
            {:ok, link} -> String.contains?(link, ":1.2/")
            _ -> false
          end
        end)
      end)
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp find_usb_device_path(path) do
    # Walk up the sysfs hierarchy to find a directory with idVendor and idProduct
    check_path = fn check_path, p ->
      vendor_file = Path.join(p, "idVendor")

      if File.exists?(vendor_file) do
        p
      else
        parent = Path.dirname(p)

        if parent == p do
          # Reached root, return original path
          path
        else
          check_path.(check_path, parent)
        end
      end
    end

    check_path.(check_path, path)
  end

  defp read_hex_file(file_path) do
    case File.read(file_path) do
      {:ok, content} ->
        content
        |> String.trim()
        |> String.to_integer(16)

      {:error, _} ->
        0
    end
  end
end
