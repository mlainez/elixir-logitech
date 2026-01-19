# Start the MockBackend Agent before tests run
{:ok, _} = LogitechReceiver.HID.MockBackend.start_link()

ExUnit.start()

# Reset mock backend after each test
ExUnit.after_suite(fn _results ->
  LogitechReceiver.HID.MockBackend.reset()
end)
