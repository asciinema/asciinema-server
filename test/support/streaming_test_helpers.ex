defmodule Asciinema.StreamingTestHelpers do
  import ExUnit.Assertions

  def await_offline(stream, timeout \\ 2_000) do
    assert_eventually(
      fn ->
        assert %{live: false} = stream = Asciinema.Streaming.get_stream(stream.id)
        stream
      end,
      timeout
    )
  end

  def assert_eventually(assertion, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    retry_until(assertion, deadline)
  end

  defp retry_until(assertion, deadline) do
    assertion.()
  rescue
    error in ExUnit.AssertionError ->
      if System.monotonic_time(:millisecond) >= deadline do
        reraise error, __STACKTRACE__
      end

      Process.sleep(10)
      retry_until(assertion, deadline)
  end
end
