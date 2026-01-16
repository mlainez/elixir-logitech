defmodule LogitechReceiver.Application do
  @moduledoc """
  Main application for Logitech Receiver device detection.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      LogitechReceiver.ReceiverManager
    ]

    opts = [strategy: :one_for_one, name: LogitechReceiver.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
