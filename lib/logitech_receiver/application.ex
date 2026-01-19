defmodule LogitechReceiver.Application do
  @moduledoc """
  Main application for Logitech Receiver device detection.
  """

  use Application

  @impl true
  def start(_type, _args) do
    # Always start the Registry (needed for PairedDevice GenServers)
    # In test environment, optionally skip starting ReceiverManager
    # This allows tests to control when devices are discovered
    children = [
      {Registry, keys: :unique, name: LogitechReceiver.Registry}
    ]

    children =
      if Application.get_env(:logitech_receiver, :auto_start_receiver_manager, true) do
        children ++ [LogitechReceiver.ReceiverManager]
      else
        children
      end

    opts = [strategy: :one_for_one, name: LogitechReceiver.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
