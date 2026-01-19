defmodule LogitechReceiver.TestHelpers do
  @moduledoc """
  Helper functions for tests
  """

  import Bitwise

  @doc """
  Creates a HID++ short message (0x10) with the given parameters
  """
  def build_short_message(device_index, sub_id, address, params \\ []) do
    params_padded = params ++ List.duplicate(0x00, 3 - length(params))
    [0x10, device_index, sub_id, address] ++ params_padded
  end

  @doc """
  Creates a HID++ long message (0x11) with the given parameters
  """
  def build_long_message(device_index, feature_index, function_id, sw_id, params \\ []) do
    params_padded = params ++ List.duplicate(0x00, 16 - length(params))
    [0x11, device_index, feature_index, function_id <<< 4 ||| (sw_id &&& 0x0F)] ++ params_padded
  end

  @doc """
  Creates an error response (0x8F)
  """
  def build_error_response(device_index, feature_index, function_id, sw_id, error_code) do
    [0x11, device_index, 0x8F, function_id <<< 4 ||| (sw_id &&& 0x0F), feature_index, error_code] ++
      List.duplicate(0x00, 14)
  end

  @doc """
  Simulates a device pairing info response for HID++ 1.0 enumeration
  """
  def build_pairing_info(device_index, device_type, _name_length) do
    # Register 0xB5: B5 3F pp tt 00 where pp=device index, tt=device type
    build_short_message(0xFF, 0x8F, 0xB5, [0x3F, device_index, device_type])
  end

  @doc """
  Waits for a GenServer to reach a certain state
  """
  def wait_for_state(pid, check_fn, timeout \\ 1000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    wait_loop = fn wait_loop ->
      state = :sys.get_state(pid)

      if check_fn.(state) do
        {:ok, state}
      else
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          wait_loop.(wait_loop)
        else
          {:timeout, state}
        end
      end
    end

    wait_loop.(wait_loop)
  end
end
