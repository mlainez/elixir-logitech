defmodule LogitechReceiver.Config do
  @moduledoc """
  Configuration for Logitech device monitoring.
  """

  @doc "Get device name from device state or fall back to generic name"
  @spec get_device_name(String.t(), String.t()) :: String.t()
  def get_device_name(device_path, product_name) do
    case Application.get_env(:logitech_receiver, :device_names, %{})[device_path] do
      nil -> product_name || "Unknown Device"
      name -> name
    end
  end

  @doc "Should log HID packets for debugging?"
  @spec debug_hid_packets?() :: boolean()
  def debug_hid_packets? do
    Application.get_env(:logitech_receiver, :debug_hid_packets, false)
  end

  @doc "Logitech vendor ID"
  @spec vendor_id() :: integer()
  def vendor_id do
    0x046D
  end
end
