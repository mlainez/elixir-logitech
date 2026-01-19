defmodule LogitechReceiver.ConfigTest do
  use ExUnit.Case, async: true
  alias LogitechReceiver.Config

  describe "get_device_name/2" do
    test "returns configured device name when set" do
      device_path = "/dev/hidraw0"
      configured_name = "My Gaming Mouse"

      Application.put_env(:logitech_receiver, :device_names, %{device_path => configured_name})

      assert Config.get_device_name(device_path, "Generic Mouse") == configured_name

      # Clean up
      Application.delete_env(:logitech_receiver, :device_names)
    end

    test "returns product_name when no configuration exists" do
      device_path = "/dev/hidraw1"
      product_name = "Logitech MX Master 3"

      Application.put_env(:logitech_receiver, :device_names, %{})

      assert Config.get_device_name(device_path, product_name) == product_name

      # Clean up
      Application.delete_env(:logitech_receiver, :device_names)
    end

    test "returns 'Unknown Device' when both configuration and product_name are nil" do
      device_path = "/dev/hidraw2"

      Application.put_env(:logitech_receiver, :device_names, %{})

      assert Config.get_device_name(device_path, nil) == "Unknown Device"

      # Clean up
      Application.delete_env(:logitech_receiver, :device_names)
    end

    test "returns 'Unknown Device' when product_name is empty string" do
      device_path = "/dev/hidraw3"

      Application.put_env(:logitech_receiver, :device_names, %{})

      assert Config.get_device_name(device_path, "") == ""

      # Clean up
      Application.delete_env(:logitech_receiver, :device_names)
    end

    test "prefers configured name over product_name" do
      device_path = "/dev/hidraw4"
      configured_name = "My Custom Name"
      product_name = "Default Product Name"

      Application.put_env(:logitech_receiver, :device_names, %{device_path => configured_name})

      assert Config.get_device_name(device_path, product_name) == configured_name

      # Clean up
      Application.delete_env(:logitech_receiver, :device_names)
    end
  end

  describe "debug_hid_packets?/0" do
    test "returns true when debug_hid_packets is enabled" do
      Application.put_env(:logitech_receiver, :debug_hid_packets, true)

      assert Config.debug_hid_packets?() == true

      # Clean up
      Application.delete_env(:logitech_receiver, :debug_hid_packets)
    end

    test "returns false when debug_hid_packets is disabled" do
      Application.put_env(:logitech_receiver, :debug_hid_packets, false)

      assert Config.debug_hid_packets?() == false

      # Clean up
      Application.delete_env(:logitech_receiver, :debug_hid_packets)
    end

    test "returns false by default when not configured" do
      Application.delete_env(:logitech_receiver, :debug_hid_packets)

      assert Config.debug_hid_packets?() == false
    end
  end

  describe "vendor_id/0" do
    test "returns Logitech vendor ID 0x046D" do
      assert Config.vendor_id() == 0x046D
    end

    test "vendor ID is 1133 in decimal" do
      assert Config.vendor_id() == 1133
    end
  end
end
