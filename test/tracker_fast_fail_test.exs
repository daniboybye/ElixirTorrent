defmodule TrackerFastFailTest do
  use ExUnit.Case, async: true

  test "fast_fail_request_opts caps HTTP and UDP budgets for under-target announces" do
    opts = Tracker.fast_fail_request_opts()

    assert Keyword.fetch!(opts, :http_timeout_ms) == 15_000
    assert Keyword.fetch!(opts, :max_udp_attempts) == 0
  end

  test "request! with fast_fail opts returns Error quickly on unreachable HTTP tracker" do
    hash = :crypto.strong_rand_bytes(20)
    stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

    started = System.monotonic_time(:millisecond)

    result =
      Tracker.request!(
        "http://127.0.0.1:1/announce",
        hash,
        stats,
        Tracker.fast_fail_request_opts()
      )

    elapsed = System.monotonic_time(:millisecond) - started

    assert match?(%Tracker.Error{}, result)
    assert elapsed < 5_000
  end

  test "request! drops a tracker whose scheme it does not speak instead of raising" do
    hash = :crypto.strong_rand_bytes(20)
    stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

    for announce <- ["wss://127.0.0.1:1/announce", "ws://127.0.0.1:1/announce", "garbage"] do
      # "never" is what makes `PeerDiscovery.Announce` stop asking this URL.
      assert %Tracker.Error{reason: :unsupported_scheme, retry_in: "never"} ==
               Tracker.request!(announce, hash, stats)
    end
  end

  test "request! before the Torrent.Model row exists is a classified short-retry error, not nil" do
    hash = :crypto.strong_rand_bytes(20)
    refute Torrent.has_hash?(hash)

    # Nothing is sent on the wire (no counters to put in the announce), so no
    # network is touched; HTTP and UDP shapes share the same classification.
    expected = %Tracker.Error{reason: :model_not_ready, retry_in: 5}

    assert expected == Tracker.request!("http://127.0.0.1:1/announce", hash)
    assert {nil, ^expected} = Tracker.request_with_event!("http://127.0.0.1:1/announce", hash)
    assert {nil, ^expected} = Tracker.request_with_event!("udp://127.0.0.1:1/announce", hash)
  end
end
