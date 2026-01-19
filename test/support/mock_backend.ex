defmodule LogitechReceiver.HID.MockBackend do
  @moduledoc """
  Mock implementation of HID backend for testing.

  This backend simulates HID device operations without accessing real hardware
  or file system. It maintains an in-memory state of mock devices and their responses.

  ## Configuration

  You can configure mock devices and responses using the application environment:

      Application.put_env(:logitech_receiver, :mock_devices, [
        %{
          path: "/mock/hidraw0",
          vendor_id: 0x046D,
          product_id: 0xC52B,
          name: "hidraw0",
          syspath: "/sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/1-2:1.2"
        }
      ])
      
      Application.put_env(:logitech_receiver, :mock_responses, %{
        "/mock/hidraw0" => %{
          # Map of request patterns to responses
          <<0x10, 0xFF, 0x00, 0x00, _::binary>> => <<0x10, 0xFF, 0x00, 0x00, 0x01, 0x00, 0x00>>
        }
      })
  """
  @behaviour LogitechReceiver.HID.Backend

  use Agent
  require Logger

  @default_devices [
    %{
      path: "/mock/hidraw0",
      vendor_id: 0x046D,
      product_id: 0xC52B,
      name: "hidraw0",
      syspath: "/sys/devices/pci0000:00/0000:00:14.0/usb1/1-2/1-2:1.2"
    }
  ]

  # Start the Agent for maintaining state
  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        %{
          devices: Application.get_env(:logitech_receiver, :mock_devices, @default_devices),
          responses: Application.get_env(:logitech_receiver, :mock_responses, %{}),
          read_queue: %{},
          io_history: []
        }
      end,
      name: __MODULE__
    )
  end

  # Public API for test setup

  @doc """
  Set mock devices that will be returned by enumerate_devices/0.
  """
  def set_devices(devices) do
    Agent.update(__MODULE__, fn state ->
      %{state | devices: devices}
    end)
  end

  @doc """
  Set a response for a specific device path and request pattern.
  The pattern can use binary pattern matching.
  """
  def set_response(device_path, request_pattern, response) do
    Agent.update(__MODULE__, fn state ->
      device_responses = Map.get(state.responses, device_path, %{})
      updated_responses = Map.put(device_responses, request_pattern, response)
      %{state | responses: Map.put(state.responses, device_path, updated_responses)}
    end)
  end

  @doc """
  Queue a response for hid_read/2 on a specific device path.
  """
  def queue_read_response(device_path, response) do
    Agent.update(__MODULE__, fn state ->
      queue = Map.get(state.read_queue, device_path, [])
      updated_queue = queue ++ [response]
      %{state | read_queue: Map.put(state.read_queue, device_path, updated_queue)}
    end)
  end

  @doc """
  Get the I/O history for testing assertions.
  Returns list of tuples: {:write, path, data} | {:read, path, timeout} | {:io_sync, path, request, timeout}
  """
  def get_io_history do
    Agent.get(__MODULE__, fn state -> state.io_history end)
  end

  @doc """
  Clear all I/O history.
  """
  def clear_io_history do
    Agent.update(__MODULE__, fn state ->
      %{state | io_history: []}
    end)
  end

  @doc """
  Reset the mock backend to default state.
  """
  def reset do
    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, fn _state ->
        %{
          devices: @default_devices,
          responses: %{},
          read_queue: %{},
          io_history: []
        }
      end)
    end
  end

  # Backend callbacks

  @impl true
  def hid_write(path, data) do
    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, fn state ->
        %{state | io_history: state.io_history ++ [{:write, path, data}]}
      end)
    end

    Logger.debug("[MockBackend] hid_write: #{path}, data: #{inspect(data, limit: :infinity)}")
    :ok
  end

  @impl true
  def hid_read(path, timeout_ms) do
    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, fn state ->
        %{state | io_history: state.io_history ++ [{:read, path, timeout_ms}]}
      end)

      # Check if there's a queued response
      response =
        Agent.get_and_update(__MODULE__, fn state ->
          queue = Map.get(state.read_queue, path, [])

          case queue do
            [response | rest] ->
              updated_queue = Map.put(state.read_queue, path, rest)
              {response, %{state | read_queue: updated_queue}}

            [] ->
              {nil, state}
          end
        end)

      Logger.debug(
        "[MockBackend] hid_read: #{path}, timeout: #{timeout_ms}ms, response: #{inspect(response)}"
      )

      response
    else
      Logger.warning("[MockBackend] Agent not started, returning nil")
      nil
    end
  end

  @impl true
  def hid_io_sync(path, request, timeout_ms) do
    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, fn state ->
        %{state | io_history: state.io_history ++ [{:io_sync, path, request, timeout_ms}]}
      end)

      # Look up response based on request pattern
      response =
        Agent.get(__MODULE__, fn state ->
          device_responses = Map.get(state.responses, path, %{})

          # Try to find a matching pattern
          Enum.find_value(device_responses, fn {pattern, response} ->
            if match_pattern?(request, pattern) do
              response
            end
          end)
        end)

      case response do
        nil ->
          Logger.debug("[MockBackend] hid_io_sync: #{path}, no mock response configured")
          {:error, :no_mock_response}

        data when is_binary(data) ->
          Logger.debug(
            "[MockBackend] hid_io_sync: #{path}, returning mock response: #{inspect(data, limit: :infinity)}"
          )

          {:ok, data}

        error_tuple ->
          Logger.debug(
            "[MockBackend] hid_io_sync: #{path}, returning mock error: #{inspect(error_tuple)}"
          )

          error_tuple
      end
    else
      Logger.warning("[MockBackend] Agent not started")
      {:error, :agent_not_started}
    end
  end

  @impl true
  def enumerate_devices do
    if Process.whereis(__MODULE__) do
      devices = Agent.get(__MODULE__, fn state -> state.devices end)
      Logger.debug("[MockBackend] enumerate_devices: returning #{length(devices)} devices")
      {:ok, devices}
    else
      Logger.warning("[MockBackend] Agent not started, returning default devices")
      {:ok, @default_devices}
    end
  end

  @impl true
  def get_device_info_from_sysfs(path) do
    device_name = Path.basename(path)

    if Process.whereis(__MODULE__) do
      devices = Agent.get(__MODULE__, fn state -> state.devices end)

      # Find device by path
      device = Enum.find(devices, fn d -> d.path == path end)

      case device do
        nil ->
          Logger.debug("[MockBackend] get_device_info_from_sysfs: device not found: #{path}")
          %{vendor_id: 0, product_id: 0, syspath: "/sys/mock/#{device_name}"}

        device ->
          Logger.debug("[MockBackend] get_device_info_from_sysfs: #{path}")

          %{
            vendor_id: device.vendor_id,
            product_id: device.product_id,
            syspath: device.syspath
          }
      end
    else
      Logger.warning("[MockBackend] Agent not started")
      %{vendor_id: 0, product_id: 0, syspath: "/sys/mock/#{device_name}"}
    end
  end

  @impl true
  def open(path) do
    Logger.debug("[MockBackend] open: #{path}")
    {:ok, path}
  end

  @impl true
  def close(_device) do
    Logger.debug("[MockBackend] close")
    :ok
  end

  # Private helpers

  defp match_pattern?(data, pattern) when is_binary(pattern) do
    # Exact match
    data == pattern
  end

  defp match_pattern?(data, pattern) when is_function(pattern, 1) do
    # Function pattern matcher
    pattern.(data)
  end

  defp match_pattern?(_data, _pattern) do
    false
  end
end
