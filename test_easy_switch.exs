LogitechReceiver.Application.start(:normal, [])
Process.sleep(1500)

receiver_path = "/dev/hidraw5"
receiver_manager = Process.whereis(LogitechReceiver.ReceiverManager)
state = :sys.get_state(receiver_manager)
receiver_pid = Map.get(state.receivers, receiver_path)

if receiver_pid do
  receiver_state = :sys.get_state(receiver_pid)

  IO.puts("=== Monitoring device status ===")
  IO.puts("Appuyez sur le bouton easy-switch de votre souris pour changer de host")
  IO.puts("Le status devrait passer à offline après 2 échecs (1 seconde)")
  IO.puts("")

  for i <- 1..100 do
    Process.sleep(500)

    receiver_state = :sys.get_state(receiver_pid)

    for {index, device_pid} <- receiver_state.paired_devices do
      if is_pid(device_pid) and Process.alive?(device_pid) do
        device_state = :sys.get_state(device_pid)
        IO.write("\r[#{i * 0.5}s] Device #{index}: #{device_state.status} (failures: #{device_state.consecutive_ping_failures})    ")
      end
    end
  end

  IO.puts("\n\n=== Test terminé ===")
end
