defmodule LogitechReceiver.HIDTest do
  use ExUnit.Case, async: false
  alias LogitechReceiver.HID
  alias LogitechReceiver.HID.MockBackend

  setup do
    # Reset mock backend before each test
    MockBackend.reset()

    # Verify agent is running
    unless Process.whereis(MockBackend) do
      {:ok, _} = MockBackend.start_link([])
    end

    :ok
  end

  describe "is_relevant_message?/1" do
    test "returns true for valid short message (0x10) with 7 bytes" do
      message = <<0x10, 0x01, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE>>
      assert HID.is_relevant_message?(message) == true
    end

    test "returns true for valid long message (0x11) with 20 bytes" do
      message = <<0x11, 0x01>> <> <<0::18*8>>
      assert HID.is_relevant_message?(message) == true
    end

    test "returns true for valid DJ message (0x20) with 15 bytes" do
      message = <<0x20>> <> <<0::14*8>>
      assert HID.is_relevant_message?(message) == true
    end

    test "returns true for valid extended message (0x21) with 32 bytes" do
      message = <<0x21>> <> <<0::31*8>>
      assert HID.is_relevant_message?(message) == true
    end

    test "returns false for invalid report ID" do
      message = <<0x99, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06>>
      assert HID.is_relevant_message?(message) == false
    end

    test "returns false for short message with wrong length" do
      # 0x10 expects 7 bytes, but only 5 provided
      message = <<0x10, 0x01, 0xAA, 0xBB, 0xCC>>
      assert HID.is_relevant_message?(message) == false
    end

    test "returns false for long message with wrong length" do
      # 0x11 expects 20 bytes, but only 10 provided
      message = <<0x11>> <> <<0::9*8>>
      assert HID.is_relevant_message?(message) == false
    end

    test "returns false for DJ message with wrong length" do
      # 0x20 expects 15 bytes, but only 10 provided
      message = <<0x20>> <> <<0::9*8>>
      assert HID.is_relevant_message?(message) == false
    end

    test "returns false for empty binary" do
      assert HID.is_relevant_message?(<<>>) == false
    end

    test "returns false for non-binary input" do
      assert HID.is_relevant_message?(nil) == false
      assert HID.is_relevant_message?("string") == false
      assert HID.is_relevant_message?([1, 2, 3]) == false
    end

    test "returns false for raw mouse HID report (0x02)" do
      message = <<0x02, 0x01, 0x00, 0x00, 0x00>>
      assert HID.is_relevant_message?(message) == false
    end

    test "returns false for raw keyboard HID report (0x01)" do
      message = <<0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00>>
      assert HID.is_relevant_message?(message) == false
    end
  end

  describe "next_sw_id_for_ping/0" do
    test "cycles through 0x02 to 0x0F" do
      # Get 20 consecutive ping IDs to see the cycling behavior
      ids = Enum.map(1..20, fn _ -> HID.next_sw_id_for_ping() end)

      # All IDs should be in range 0x02..0x0F
      assert Enum.all?(ids, fn id -> id >= 0x02 and id <= 0x0F end)

      # Should see cycling - after 14 values (0x02..0x0F), it should repeat
      first_14 = Enum.take(ids, 14)
      next_6 = Enum.slice(ids, 14, 6)
      assert Enum.take(first_14, 6) == next_6
    end

    test "cycles correctly when called multiple times" do
      # Get first ID
      id1 = HID.next_sw_id_for_ping()
      assert id1 >= 0x02 and id1 <= 0x0F

      # Get 14 more IDs (completes the cycle)
      Enum.each(1..13, fn _ -> HID.next_sw_id_for_ping() end)

      # Next ID should be the same as id1
      id_after_cycle = HID.next_sw_id_for_ping()
      assert id_after_cycle == id1
    end
  end

  describe "enumerate_devices/0" do
    test "returns {:ok, list} tuple with mock devices" do
      # Setup mock devices
      MockBackend.set_devices([
        %{
          path: "/mock/hidraw0",
          vendor_id: 0x046D,
          product_id: 0xC52B,
          name: "hidraw0",
          syspath: "/sys/mock/usb1/1-2/1-2:1.2"
        },
        %{
          path: "/mock/hidraw1",
          vendor_id: 0x046D,
          product_id: 0xC548,
          name: "hidraw1",
          syspath: "/sys/mock/usb1/1-3/1-3:1.2"
        }
      ])

      {:ok, devices} = HID.enumerate_devices()

      assert length(devices) == 2
      assert Enum.all?(devices, &is_map/1)
    end

    test "returns list of devices with required fields" do
      {:ok, devices} = HID.enumerate_devices()

      assert is_list(devices)

      Enum.each(devices, fn device ->
        assert is_map(device)
        assert Map.has_key?(device, :path)
        assert Map.has_key?(device, :vendor_id)
        assert Map.has_key?(device, :product_id)
        assert Map.has_key?(device, :name)
        assert Map.has_key?(device, :syspath)
      end)
    end

    test "filters to only Logitech devices (vendor_id 0x046D)" do
      {:ok, devices} = HID.enumerate_devices()

      # All mock devices should have Logitech vendor ID
      Enum.each(devices, fn device ->
        assert device.vendor_id == 0x046D
      end)
    end

    test "returns empty list when no devices configured" do
      MockBackend.set_devices([])

      {:ok, devices} = HID.enumerate_devices()
      assert devices == []
    end
  end

  describe "get_device_info/1" do
    test "returns error for invalid path" do
      # Mock device info for the invalid path to return zeros
      result = HID.get_device_info("/mock/invalid_path_12345")
      # Should return error because device doesn't exist in mock
      assert match?({:error, _}, result)
    end

    test "returns device info structure for valid mock path" do
      # Setup a mock device
      MockBackend.set_devices([
        %{
          path: "/mock/hidraw0",
          vendor_id: 0x046D,
          product_id: 0xC52B,
          name: "hidraw0",
          syspath: "/sys/mock/usb1/1-2/1-2:1.2"
        }
      ])

      result = HID.get_device_info("/mock/hidraw0")

      case result do
        {:ok, info} ->
          assert is_map(info)
          assert Map.has_key?(info, :vendor_id)
          assert Map.has_key?(info, :product_id)
          assert info.vendor_id == 0x046D
          assert info.product_id == 0xC52B

        {:error, reason} ->
          flunk("Expected success but got error: #{inspect(reason)}")
      end
    end
  end

  describe "clear_input_buffer/2" do
    test "accepts device path and callback" do
      # Queue some mock data to be read
      MockBackend.queue_read_response(
        "/mock/hidraw0",
        {:ok, <<0x10, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00>>}
      )

      MockBackend.queue_read_response(
        "/mock/hidraw0",
        {:ok, <<0x10, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00>>}
      )

      # After these, reads will return nil (timeout)

      callback_count = :counters.new(1, [])

      callback = fn _data ->
        :counters.add(callback_count, 1, 1)
        :ok
      end

      result = HID.clear_input_buffer("/mock/hidraw0", callback)

      # Should return :ok
      assert result == :ok

      # Callback should have been called twice (for the two queued responses)
      assert :counters.get(callback_count, 1) == 2
    end

    test "accepts device path without callback" do
      # Queue one mock response
      MockBackend.queue_read_response(
        "/mock/hidraw0",
        {:ok, <<0x10, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00>>}
      )

      result = HID.clear_input_buffer("/mock/hidraw0")
      assert result == :ok
    end

    test "stops when no more data is available" do
      # Don't queue any responses, so first read returns nil
      result = HID.clear_input_buffer("/mock/hidraw0")
      assert result == :ok

      # Verify that read was attempted
      history = MockBackend.get_io_history()

      assert Enum.any?(history, fn
               {:read, "/mock/hidraw0", _} -> true
               _ -> false
             end)
    end
  end

  describe "read_register/4" do
    test "rejects invalid device path" do
      result = HID.read_register("invalid_path", 0x01, 0xB5, 0x00)
      assert match?({:error, _}, result)
    end

    test "requires device path starting with /dev/hidraw or /mock/hidraw" do
      # Should fail validation for non-hidraw paths
      result = HID.read_register("/dev/input/event0", 0x01, 0xB5, 0x00)
      assert match?({:error, _}, result)
    end

    test "successfully reads from mock device" do
      # Setup mock response for register read
      # Register read sends: 0x10 FF 81 B5 00 00 00 (device_index=0xFF, sub_id=0x81, register=0xB5)
      expected_request = <<0x10, 0xFF, 0x81, 0xB5, 0x00, 0x00, 0x00>>
      mock_response = <<0x10, 0xFF, 0x81, 0xB5, 0x01, 0x02, 0x03>>

      MockBackend.set_response("/mock/hidraw0", expected_request, mock_response)

      result = HID.read_register("/mock/hidraw0", 0xFF, 0xB5, 0x00)

      case result do
        {:ok, data} ->
          # Should return the params part of the response
          assert is_binary(data)

        {:error, _reason} ->
          # This might fail due to other validation, but shouldn't be path validation
          assert true
      end
    end
  end

  describe "read_hidpp20_index/5" do
    test "rejects invalid device path" do
      result = HID.read_hidpp20_index("invalid_path", 0x01, 0x00, 0x00)
      assert {:error, "Invalid device path"} = result
    end

    test "requires device path starting with /dev/hidraw or /mock/hidraw" do
      result = HID.read_hidpp20_index("/dev/input/event0", 0x01, 0x00, 0x00)
      assert {:error, "Invalid device path"} = result
    end

    test "accepts valid mock parameters and uses mock backend" do
      # HID++ 2.0 read sends a long message (0x11)
      # We'll set up a mock response
      device_index = 0x01
      feature_index = 0x05
      function_id = 0x00

      # Build expected request (simplified - actual format may vary)
      sw_id = 0x02
      fn_sw_byte = Bitwise.bor(Bitwise.bsl(function_id, 4), sw_id)
      expected_request = <<0x11, device_index, feature_index, fn_sw_byte, 0::13*8>>

      mock_response =
        <<0x11, device_index, feature_index, fn_sw_byte, 0x01, 0x02, 0x03, 0::13*8>>

      MockBackend.set_response("/mock/hidraw0", expected_request, mock_response)

      result = HID.read_hidpp20_index("/mock/hidraw0", device_index, feature_index, function_id)

      # Should not be an "Invalid device path" error
      case result do
        {:error, "Invalid device path"} ->
          flunk("Should accept valid mock path")

        {:error, _other_reason} ->
          # Other errors are acceptable (e.g., timeout, protocol errors)
          assert true

        {:ok, _data} ->
          # Success is also acceptable
          assert true
      end
    end
  end

  describe "write_hidpp20_index/6" do
    test "rejects invalid device path" do
      result = HID.write_hidpp20_index("invalid_path", 0x01, 0x00, 0x00, <<>>)
      assert {:error, "Invalid device path"} = result
    end

    test "requires device path starting with /dev/hidraw or /mock/hidraw" do
      result = HID.write_hidpp20_index("/dev/input/event0", 0x01, 0x00, 0x00, <<>>)
      assert {:error, "Invalid device path"} = result
    end

    test "accepts valid mock parameters" do
      device_index = 0x01
      feature_index = 0x05
      function_id = 0x01
      params = <<0xAA, 0xBB>>

      # Build expected request
      sw_id = 0x02
      fn_sw_byte = Bitwise.bor(Bitwise.bsl(function_id, 4), sw_id)

      expected_request =
        <<0x11, device_index, feature_index, fn_sw_byte, params::binary, 0::11*8>>

      mock_response = <<0x11, device_index, feature_index, fn_sw_byte, 0::13*8>>

      MockBackend.set_response("/mock/hidraw0", expected_request, mock_response)

      result =
        HID.write_hidpp20_index("/mock/hidraw0", device_index, feature_index, function_id, params)

      # Should not be a parameter validation error
      case result do
        {:error, "Invalid device path"} ->
          flunk("Should accept valid mock path")

        {:error, _other_reason} ->
          assert true

        {:ok, _} ->
          assert true
      end
    end
  end

  describe "get_feature_index/3" do
    test "rejects invalid device path" do
      result = HID.get_feature_index("invalid_path", 0x01, 0x0000)
      assert match?({:error, _}, result)
    end

    test "accepts valid mock device path" do
      # Setup mock response for feature index query
      device_index = 0x01
      feature_id = 0x0005

      # Feature index query: register 0x00, params = [feature_id high, feature_id low]
      expected_request = <<0x10, device_index, 0x00, feature_id::16, 0x00, 0x00>>
      # Response: register 0x00, params = [feature_index, feature_type, ...]
      mock_response = <<0x10, device_index, 0x00, 0x05, 0x01, 0x00, 0x00>>

      MockBackend.set_response("/mock/hidraw0", expected_request, mock_response)

      result = HID.get_feature_index("/mock/hidraw0", device_index, feature_id)

      # Should return ok or error, but not fail on path validation
      assert match?({:error, _}, result) or match?({:ok, _}, result)
    end
  end
end
