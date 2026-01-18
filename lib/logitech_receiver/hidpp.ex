defmodule LogitechReceiver.HIDpp do
  @moduledoc """
  HID++ protocol constants and utilities for Logitech devices.
  """

  # Report IDs
  @short_message_id 0x10
  @long_message_id 0x11

  # Special device numbers
  @receiver_number 0xFF

  # HID++ 2.0 Features
  @feature_root 0x0000
  @feature_device_name 0x0005
  @feature_device_friendly_name 0x0007
  @feature_battery_status 0x1000
  @feature_unified_battery 0x1004
  @feature_change_host 0x1814
  @feature_hosts_info 0x1815
  @feature_wireless_device_status 0x1D4B

  # HID++ 1.0 Registers
  @register_receiver_connection 0x02
  # RECEIVER_INFO is a long register (0x2B5 = 0x200 | 0xB5)
  @register_receiver_info 0x2B5
  @register_bolt_pairing 0x2C1
  @register_bolt_unique_id 0x2FB

  # Receiver info sub-registers (Unifying)
  @sub_register_pairing_info 0x20
  @sub_register_extended_pairing_info 0x30
  @sub_register_device_name 0x40

  # Bolt receiver sub-registers
  @sub_register_bolt_pairing_info 0x50
  @sub_register_bolt_device_name 0x60

  # Message sizes
  @short_message_size 20
  @long_message_size 20

  # Timeouts (ms)
  @ping_timeout 500
  @feature_request_timeout 1000

  def short_message_id, do: @short_message_id
  def long_message_id, do: @long_message_id
  def receiver_number, do: @receiver_number

  def feature_root, do: @feature_root
  def feature_device_name, do: @feature_device_name
  def feature_device_friendly_name, do: @feature_device_friendly_name
  def feature_battery_status, do: @feature_battery_status
  def feature_unified_battery, do: @feature_unified_battery
  def feature_change_host, do: @feature_change_host
  def feature_hosts_info, do: @feature_hosts_info
  def feature_wireless_device_status, do: @feature_wireless_device_status

  def register_receiver_connection, do: @register_receiver_connection
  def register_receiver_info, do: @register_receiver_info
  def register_bolt_pairing, do: @register_bolt_pairing
  def register_bolt_unique_id, do: @register_bolt_unique_id
  def sub_register_pairing_info, do: @sub_register_pairing_info
  def sub_register_extended_pairing_info, do: @sub_register_extended_pairing_info
  def sub_register_device_name, do: @sub_register_device_name
  def sub_register_bolt_pairing_info, do: @sub_register_bolt_pairing_info
  def sub_register_bolt_device_name, do: @sub_register_bolt_device_name

  def short_message_size, do: @short_message_size
  def long_message_size, do: @long_message_size

  def ping_timeout, do: @ping_timeout
  def feature_request_timeout, do: @feature_request_timeout

  @doc """
  Encode a short HID++ message.

  Returns a 20-byte message for HID++ short protocol.
  """
  def encode_short_message(device_number, data) when byte_size(data) <= 16 do
    [
      short_message_id(),
      device_number,
      data <> String.duplicate(<<0>>, 16 - byte_size(data))
    ]
    |> IO.iodata_to_binary()
  end

  @doc """
  Encode a long HID++ message.

  Returns a 20-byte message for HID++ long protocol.
  """
  def encode_long_message(device_number, data) when byte_size(data) <= 17 do
    [
      long_message_id(),
      device_number,
      data <> String.duplicate(<<0>>, 17 - byte_size(data))
    ]
    |> IO.iodata_to_binary()
  end

  @doc """
  Parse an incoming HID++ message.

  Returns {:ok, {report_id, device_number, data}} or {:error, reason}
  """
  def parse_message(<<@short_message_id, device_number, data::binary-size(16), _rest::binary>>) do
    {:ok, {@short_message_id, device_number, data}}
  end

  def parse_message(<<@long_message_id, device_number, data::binary-size(17), _rest::binary>>) do
    {:ok, {@long_message_id, device_number, data}}
  end

  def parse_message(_other) do
    {:error, :invalid_message}
  end
end
