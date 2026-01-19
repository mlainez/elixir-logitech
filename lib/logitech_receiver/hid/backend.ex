defmodule LogitechReceiver.HID.Backend do
  @moduledoc """
  Behavior defining the interface for HID operations.

  This allows us to mock HID operations in tests without touching real hardware.
  The production implementation uses actual NIF calls, while tests use a mock.
  """

  @doc """
  Write data to HID device.
  """
  @callback hid_write(path :: String.t(), data :: binary()) :: :ok | {:error, term()}

  @doc """
  Read from HID device with timeout.
  Returns nil on timeout, {:ok, binary} on success.
  """
  @callback hid_read(path :: String.t(), timeout_ms :: integer()) ::
              nil | {:ok, binary()} | {:error, term()}

  @doc """
  Synchronized HID I/O operation (write then read).
  """
  @callback hid_io_sync(path :: String.t(), request :: binary(), timeout_ms :: integer()) ::
              {:ok, binary()} | {:error, term()}

  @doc """
  Enumerate HID devices on the system.
  Returns {:ok, list of device maps} or {:error, reason}.
  """
  @callback enumerate_devices() :: {:ok, [map()]} | {:error, term()}

  @doc """
  Get device information from sysfs.
  """
  @callback get_device_info_from_sysfs(path :: String.t()) :: map()

  @doc """
  Open a HID device.
  """
  @callback open(path :: String.t()) :: {:ok, term()} | {:error, String.t()}

  @doc """
  Close a HID device.
  """
  @callback close(device :: term()) :: :ok
end
