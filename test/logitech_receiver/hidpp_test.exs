defmodule LogitechReceiver.HIDppTest do
  use ExUnit.Case, async: true
  alias LogitechReceiver.HIDpp

  describe "encode_short_message/2" do
    test "encodes a short message with minimal data" do
      device_number = 0x01
      data = <<0xAA, 0xBB>>

      result = HIDpp.encode_short_message(device_number, data)

      # Short message: 1 byte report_id + 1 byte device + 16 bytes data = 18 bytes
      assert byte_size(result) == 18
      assert <<report_id, dev_num, payload::binary-size(16)>> = result
      assert report_id == HIDpp.short_message_id()
      assert dev_num == device_number
      # First 2 bytes should be the data, rest should be zeros
      assert <<0xAA, 0xBB, rest::binary>> = payload
      assert rest == <<0::14*8>>
    end

    test "encodes a short message with maximum data (16 bytes)" do
      device_number = 0xFF
      data = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16>>

      result = HIDpp.encode_short_message(device_number, data)

      assert byte_size(result) == 18
      assert <<report_id, dev_num, payload::binary-size(16)>> = result
      assert report_id == 0x10
      assert dev_num == 0xFF
      assert payload == data
    end

    test "encodes a short message with empty data" do
      device_number = 0x02
      data = <<>>

      result = HIDpp.encode_short_message(device_number, data)

      assert byte_size(result) == 18
      assert <<0x10, 0x02, payload::binary-size(16)>> = result
      assert payload == <<0::16*8>>
    end

    test "pads short message with zeros" do
      device_number = 0x03
      data = <<0xFF, 0xAA, 0x55>>

      result = HIDpp.encode_short_message(device_number, data)

      assert <<0x10, 0x03, 0xFF, 0xAA, 0x55, rest::binary>> = result
      assert byte_size(rest) == 13
      assert rest == <<0::13*8>>
    end
  end

  describe "encode_long_message/2" do
    test "encodes a long message with minimal data" do
      device_number = 0x01
      data = <<0xCC, 0xDD>>

      result = HIDpp.encode_long_message(device_number, data)

      # Long message: 1 byte report_id + 1 byte device + 17 bytes data = 19 bytes
      assert byte_size(result) == 19
      assert <<report_id, dev_num, payload::binary-size(17)>> = result
      assert report_id == HIDpp.long_message_id()
      assert dev_num == device_number
      assert <<0xCC, 0xDD, rest::binary>> = payload
      assert rest == <<0::15*8>>
    end

    test "encodes a long message with maximum data (17 bytes)" do
      device_number = 0xFF
      data = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17>>

      result = HIDpp.encode_long_message(device_number, data)

      assert byte_size(result) == 19
      assert <<report_id, dev_num, payload::binary-size(17)>> = result
      assert report_id == 0x11
      assert dev_num == 0xFF
      assert payload == data
    end

    test "encodes a long message with empty data" do
      device_number = 0x04
      data = <<>>

      result = HIDpp.encode_long_message(device_number, data)

      assert byte_size(result) == 19
      assert <<0x11, 0x04, payload::binary-size(17)>> = result
      assert payload == <<0::17*8>>
    end
  end

  describe "parse_message/1" do
    test "parses a valid short message" do
      device_number = 0x01
      data = <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10>>
      message = <<HIDpp.short_message_id(), device_number, data::binary, 0, 0>>

      assert {:ok, {report_id, dev_num, payload}} = HIDpp.parse_message(message)
      assert report_id == HIDpp.short_message_id()
      assert dev_num == device_number
      assert payload == data
    end

    test "parses a valid long message" do
      device_number = 0xFF
      data = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17>>
      message = <<HIDpp.long_message_id(), device_number, data::binary, 0>>

      assert {:ok, {report_id, dev_num, payload}} = HIDpp.parse_message(message)
      assert report_id == HIDpp.long_message_id()
      assert dev_num == device_number
      assert payload == data
    end

    test "returns error for invalid report ID" do
      message = <<0x99, 0x01, 0::16*8>>

      assert {:error, :invalid_message} = HIDpp.parse_message(message)
    end

    test "returns error for message too short" do
      message = <<HIDpp.short_message_id(), 0x01, 0::5*8>>

      assert {:error, :invalid_message} = HIDpp.parse_message(message)
    end

    test "returns error for empty message" do
      assert {:error, :invalid_message} = HIDpp.parse_message(<<>>)
    end

    test "parses message with extra bytes (ignores trailing data)" do
      device_number = 0x02

      data =
        <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE,
          0xFF, 0x00>>

      message = <<HIDpp.short_message_id(), device_number, data::binary, 0, 0, 0xFF, 0xFF, 0xFF>>

      assert {:ok, {report_id, dev_num, payload}} = HIDpp.parse_message(message)
      assert report_id == HIDpp.short_message_id()
      assert dev_num == device_number
      assert payload == data
    end
  end

  describe "round-trip encoding/decoding" do
    test "short message can be encoded and parsed" do
      device_number = 0x05

      original_data =
        <<0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0,
          0xF0, 0x00>>

      encoded = HIDpp.encode_short_message(device_number, original_data)
      assert {:ok, {_report_id, parsed_device, parsed_data}} = HIDpp.parse_message(encoded)

      assert parsed_device == device_number
      assert parsed_data == original_data
    end

    test "long message can be encoded and parsed" do
      device_number = 0x06
      original_data = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17>>

      encoded = HIDpp.encode_long_message(device_number, original_data)
      assert {:ok, {_report_id, parsed_device, parsed_data}} = HIDpp.parse_message(encoded)

      assert parsed_device == device_number
      assert parsed_data == original_data
    end
  end

  describe "constant getters" do
    test "short_message_id returns 0x10" do
      assert HIDpp.short_message_id() == 0x10
    end

    test "long_message_id returns 0x11" do
      assert HIDpp.long_message_id() == 0x11
    end

    test "receiver_number returns 0xFF" do
      assert HIDpp.receiver_number() == 0xFF
    end

    test "feature_root returns 0x0000" do
      assert HIDpp.feature_root() == 0x0000
    end

    test "feature_device_name returns 0x0005" do
      assert HIDpp.feature_device_name() == 0x0005
    end

    test "feature_device_friendly_name returns 0x0007" do
      assert HIDpp.feature_device_friendly_name() == 0x0007
    end

    test "feature_battery_status returns 0x1000" do
      assert HIDpp.feature_battery_status() == 0x1000
    end

    test "feature_unified_battery returns 0x1004" do
      assert HIDpp.feature_unified_battery() == 0x1004
    end

    test "feature_change_host returns 0x1814" do
      assert HIDpp.feature_change_host() == 0x1814
    end

    test "feature_hosts_info returns 0x1815" do
      assert HIDpp.feature_hosts_info() == 0x1815
    end

    test "feature_wireless_device_status returns 0x1D4B" do
      assert HIDpp.feature_wireless_device_status() == 0x1D4B
    end

    test "register_receiver_connection returns 0x02" do
      assert HIDpp.register_receiver_connection() == 0x02
    end

    test "register_receiver_info returns 0x2B5" do
      assert HIDpp.register_receiver_info() == 0x2B5
    end

    test "register_bolt_pairing returns 0x2C1" do
      assert HIDpp.register_bolt_pairing() == 0x2C1
    end

    test "register_bolt_unique_id returns 0x2FB" do
      assert HIDpp.register_bolt_unique_id() == 0x2FB
    end

    test "sub_register_pairing_info returns 0x20" do
      assert HIDpp.sub_register_pairing_info() == 0x20
    end

    test "sub_register_extended_pairing_info returns 0x30" do
      assert HIDpp.sub_register_extended_pairing_info() == 0x30
    end

    test "sub_register_device_name returns 0x40" do
      assert HIDpp.sub_register_device_name() == 0x40
    end

    test "sub_register_bolt_pairing_info returns 0x50" do
      assert HIDpp.sub_register_bolt_pairing_info() == 0x50
    end

    test "sub_register_bolt_device_name returns 0x60" do
      assert HIDpp.sub_register_bolt_device_name() == 0x60
    end

    test "short_message_size returns 20" do
      assert HIDpp.short_message_size() == 20
    end

    test "long_message_size returns 20" do
      assert HIDpp.long_message_size() == 20
    end

    test "ping_timeout returns 500" do
      assert HIDpp.ping_timeout() == 500
    end

    test "feature_request_timeout returns 1000" do
      assert HIDpp.feature_request_timeout() == 1000
    end
  end
end
