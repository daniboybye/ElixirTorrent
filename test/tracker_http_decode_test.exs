defmodule TrackerHTTPDecodeTest do
  use ExUnit.Case, async: true

  alias Tracker.{Error, Response}

  describe "badarg_error_for_test (a bare :badarg is never reported as such)" do
    test "a host with no address records is written off for the session" do
      # Hackney raises :badarg instead of returning :nxdomain when the name has
      # neither an A nor an AAAA record, so without this the defunct tracker was
      # re-announced every cycle. `retry_in: "never"` is what makes
      # PeerDiscovery.Announce drop it from the rotation.
      assert %Error{reason: {:nxdomain, "tracker.invalid"}, retry_in: "never"} =
               Tracker.badarg_error_for_test("http://tracker.invalid:80/announce")
    end

    test "a host that does resolve is not written off, and the reason names the family" do
      # :badarg has other sources than dead DNS; only the DNS case may disable a
      # tracker permanently. The reason carries the family so the log line has
      # evidence instead of a bare atom.
      assert %Error{reason: {:connect_badarg, :inet}, retry_in: nil} =
               Tracker.badarg_error_for_test("http://127.0.0.1:1/announce")

      assert %Error{reason: {:connect_badarg, :inet6}, retry_in: nil} =
               Tracker.badarg_error_for_test("http://127.0.0.1:1/announce", :inet6)
    end

    test "with a BEP 7 source bound, an unconfirmed :badarg is a family mismatch" do
      # gen_tcp raises badarg (not einval) when the bound source address family
      # differs from the dialled address family.
      assert %Error{reason: {:bind_family_mismatch, :inet6}, retry_in: nil} =
               Tracker.badarg_error_for_test(
                 "http://127.0.0.1:1/announce",
                 :inet6,
                 {0, 0, 0, 0, 0, 0, 0, 1}
               )
    end

    test "a url with no host at all is not mistaken for a dead name" do
      assert %Error{reason: {:connect_badarg, :inet}} =
               Tracker.badarg_error_for_test("not a url")
    end
  end

  describe "decode_http_response_for_test/1 (BEP 23 compact + dictionary peers)" do
    test "parses compact IPv4 peers and interval fields" do
      peers_bin = <<1, 2, 3, 4, 6881::16, 5, 6, 7, 8, 8080::16>>

      assert %Response{
               interval: 900,
               complete: 10,
               incomplete: 5,
               peers: peers
             } =
               Tracker.decode_http_response_for_test(%{
                 "interval" => 900,
                 "complete" => 10,
                 "incomplete" => 5,
                 "peers" => peers_bin
               })

      assert length(peers) == 2
      assert hd(peers).ip == {1, 2, 3, 4}
      assert hd(peers).port == 6881
    end

    test "merges dictionary peers and peers6 compact entries" do
      v4_dict = [%{"ip" => "203.0.113.1", "port" => 6881, "peer id" => :binary.copy(<<1>>, 20)}]
      v6_bin = <<0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 9999::16>>

      assert %Response{peers: peers} =
               Tracker.decode_http_response_for_test(%{
                 "interval" => 60,
                 "peers" => v4_dict,
                 "peers6" => v6_bin
               })

      assert length(peers) == 2
      assert Enum.any?(peers, fn %Peer{ip: {203, 0, 113, 1}} -> true end)
      assert Enum.any?(peers, fn %Peer{ip: ip} -> tuple_size(ip) == 8 end)
    end

    test "ignores a malformed non-list, non-binary peers value" do
      assert %Response{peers: []} =
               Tracker.decode_http_response_for_test(%{"peers" => %{"ip" => "203.0.113.1"}})
    end

    test "cleanly skips an unsupported dictionary peer hostname" do
      assert %Response{peers: []} =
               Tracker.decode_http_response_for_test(%{
                 "peers" => [%{"ip" => "tracker-peer.invalid", "port" => 6881}]
               })
    end

    test "converts BEP 31 retry_in minutes to internal seconds" do
      assert %Error{reason: "unregistered torrent", retry_in: 300} =
               Tracker.decode_http_response_for_test(%{
                 "failure reason" => "unregistered torrent",
                 "retry in" => 5
               })

      assert %Error{retry_in: 300} =
               Tracker.decode_http_response_for_test(%{
                 "failure reason" => "overloaded",
                 "retry in" => "5"
               })

      assert %Error{retry_in: "never"} =
               Tracker.decode_http_response_for_test(%{
                 "failure reason" => "not a tracker",
                 "retry in" => "never"
               })
    end

    test "defaults interval when omitted" do
      assert %Response{interval: interval, peers: []} =
               Tracker.decode_http_response_for_test(%{"peers" => <<>>})

      assert interval == Tracker.default_interval()
    end

    test "keeps a 4-byte BEP 24 external IP from the decoded response" do
      external_ip = <<203, 0, 113, 7>>

      assert %Response{external_ip: ^external_ip} =
               Tracker.decode_http_response_for_test(%{"external ip" => external_ip})
    end

    test "keeps a 16-byte BEP 24 external IP from the decoded response" do
      external_ip = <<0x2001::16, 0xDB8::16, 0::80, 7::16>>

      assert %Response{external_ip: ^external_ip} =
               Tracker.decode_http_response_for_test(%{"external ip" => external_ip})
    end

    test "uses nil when BEP 24 external IP is absent" do
      assert %Response{external_ip: nil} = Tracker.decode_http_response_for_test(%{})
    end

    test "uses nil when BEP 24 external IP has an invalid packed length" do
      assert %Response{external_ip: nil} =
               Tracker.decode_http_response_for_test(%{"external ip" => <<1, 2, 3, 4, 5>>})
    end

    test "parses dictionary peers carrying peer id and tuple ip without DNS" do
      peer_id = :binary.copy(<<0xAB>>, 20)

      assert %Response{peers: [%Peer{id: ^peer_id, ip: {203, 0, 113, 2}, port: 6882}]} =
               Tracker.decode_http_response_for_test(%{
                 "peers" => [
                   %{"ip" => {203, 0, 113, 2}, "port" => 6882, "peer id" => peer_id}
                 ]
               })
    end

    test "merges dictionary peers6 entries with compact IPv4" do
      peer_id = :binary.copy(<<3>>, 20)

      v6_dict = [
        %{"ip" => "2001:db8::1", "port" => 7777, "peer id" => peer_id}
      ]

      assert %Response{peers: peers} =
               Tracker.decode_http_response_for_test(%{
                 "interval" => 60,
                 "peers" => <<127, 0, 0, 1, 6881::16>>,
                 "peers6" => v6_dict
               })

      assert length(peers) == 2

      assert Enum.find(peers, &match?(%Peer{ip: {127, 0, 0, 1}, port: 6881}, &1))

      assert Enum.find(peers, &match?(%Peer{port: 7777, id: ^peer_id}, &1))
    end

    test "skips dictionary peers missing a port field" do
      assert %Response{peers: []} =
               Tracker.decode_http_response_for_test(%{
                 "peers" => [%{"ip" => "203.0.113.1"}]
               })
    end
  end

  describe "merge_http_announces_for_test/1 (multi-endpoint announce merge)" do
    test "deduplicates peers and takes min interval / max counts" do
      p1 = %Peer{ip: {1, 2, 3, 4}, port: 6881}
      p2 = %Peer{ip: {5, 6, 7, 8}, port: 6882}

      a = %Response{
        interval: 1_800,
        min_interval: 1_800,
        complete: 3,
        incomplete: 7,
        peers: [p1]
      }

      b = %Response{interval: 900, complete: 10, incomplete: 2, peers: [p1, p2]}

      assert %Response{
               interval: 900,
               min_interval: 1_800,
               complete: 10,
               incomplete: 7,
               peers: merged
             } = Tracker.merge_http_announces_for_test([a, b])

      assert length(merged) == 2
      assert MapSet.new(merged) == MapSet.new([p1, p2])
    end

    test "takes the strictest minimum interval independent of response order" do
      responses = [
        %Response{interval: 1_800, min_interval: nil, complete: 1, incomplete: 1, peers: []},
        %Response{interval: 900, min_interval: 120, complete: 1, incomplete: 1, peers: []},
        %Response{
          interval: 1_200,
          min_interval: 1_800,
          complete: 1,
          incomplete: 1,
          peers: []
        }
      ]

      assert %Response{interval: 900, min_interval: 1_800} =
               Tracker.merge_http_announces_for_test(responses)

      assert %Response{interval: 900, min_interval: 1_800} =
               Tracker.merge_http_announces_for_test(Enum.reverse(responses))
    end

    test "keeps nil minimum interval when no response declares a floor" do
      a = %Response{interval: 1_800, complete: 1, incomplete: 1, peers: []}
      b = %Response{interval: 900, complete: 1, incomplete: 1, peers: []}

      assert %Response{interval: 900, min_interval: nil} =
               Tracker.merge_http_announces_for_test([a, b])
    end

    test "returns first error when every announce failed" do
      e1 = %Error{reason: :timeout}
      e2 = %Error{reason: {:http_status, 503}}

      assert %Error{reason: :timeout} = Tracker.merge_http_announces_for_test([e1, e2])
    end
  end

  describe "decode_http_scrape_body_for_test/2 (BEP 48 scrape dictionary)" do
    test "extracts per-hash scrape stats" do
      hash = :crypto.strong_rand_bytes(20)

      body =
        Bento.encode!(%{
          "files" => %{
            hash => %{"complete" => 5, "incomplete" => 12, "downloaded" => 99}
          }
        })

      assert %{seeders: 5, leechers: 12, completed: 99} =
               Tracker.decode_http_scrape_body_for_test(body, hash)
    end

    test "returns scrape failure reason from body" do
      hash = :crypto.strong_rand_bytes(20)

      body = Bento.encode!(%{"failure reason" => "unsupported scrape"})

      assert %Error{reason: "unsupported scrape"} =
               Tracker.decode_http_scrape_body_for_test(body, hash)
    end

    test "returns :scrape_no_data when hash missing from files map" do
      hash = :crypto.strong_rand_bytes(20)
      other = :crypto.strong_rand_bytes(20)

      body =
        Bento.encode!(%{
          "files" => %{other => %{"complete" => 1, "incomplete" => 2, "downloaded" => 3}}
        })

      assert %Error{reason: :scrape_no_data} =
               Tracker.decode_http_scrape_body_for_test(body, hash)
    end

    test "returns :scrape_invalid_response for non-dictionary bodies and invalid bencode" do
      hash = :crypto.strong_rand_bytes(20)

      assert %Error{reason: :scrape_invalid_response} =
               Tracker.decode_http_scrape_body_for_test(Bento.encode!(["not-a-map"]), hash)

      assert %Error{reason: :scrape_invalid_response} =
               Tracker.decode_http_scrape_body_for_test("not bencode at all", hash)
    end
  end

  describe "loopback HTTP tracker integration" do
    test "request! decodes bencoded announce via local TCP server" do
      hash = :crypto.strong_rand_bytes(20)
      peers_bin = <<127, 0, 0, 1, 6881::16>>

      body =
        Bento.encode!(%{
          "interval" => 120,
          "complete" => 1,
          "incomplete" => 2,
          "peers" => peers_bin
        })

      {port, _pid} = start_http_tracker(fn _req -> {200, body} end)

      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Response{interval: 120, peers: [%Peer{} = peer]} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )

      assert peer.ip == {127, 0, 0, 1}
    end

    test "request! preserves private tracker authentication before announce parameters" do
      hash = :crypto.strong_rand_bytes(20)
      test_pid = self()
      body = Bento.encode!(%{"interval" => 120, "peers" => <<>>})

      {port, _pid} =
        start_http_tracker(fn request ->
          send(test_pid, {:announce_request, request})
          {200, body}
        end)

      stats = [uploaded: 10, downloaded: 20, left: 30, event: Torrent.started()]

      assert %Response{interval: 120} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce?passkey=private-token&auth=opaque%2Fvalue",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )

      assert_receive {:announce_request, request}
      [request_line | _headers] = String.split(request, "\r\n")
      ["GET", request_target, "HTTP/1.1"] = String.split(request_line)

      assert String.starts_with?(
               request_target,
               "/announce?passkey=private-token&auth=opaque%2Fvalue&"
             )

      query = URI.parse(request_target).query
      params = URI.decode_query(query)

      assert params["passkey"] == "private-token"
      assert params["auth"] == "opaque/value"
      assert params["info_hash"] == hash
      assert params["uploaded"] == "10"
      assert params["downloaded"] == "20"
      assert params["left"] == "30"
    end

    test "malformed BEP 24 external IP does not discard peers from the full response" do
      hash = :crypto.strong_rand_bytes(20)
      peers_bin = <<127, 0, 0, 1, 6881::16>>

      body =
        Bento.encode!(%{
          "interval" => 120,
          "external ip" => <<1, 2, 3, 4, 5>>,
          "peers" => peers_bin
        })

      {port, _pid} = start_http_tracker(fn _req -> {200, body} end)
      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Response{external_ip: nil, peers: [%Peer{} = peer]} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )

      assert peer.ip == {127, 0, 0, 1}
      assert peer.port == 6881
    end

    test "request! parses BEP 31 retry data from a non-2xx response" do
      hash = :crypto.strong_rand_bytes(20)

      body =
        Bento.encode!(%{
          "failure reason" => "Overloaded",
          "retry in" => 5
        })

      {port, _pid} = start_http_tracker(fn _req -> {503, body} end)
      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: "Overloaded", retry_in: 300} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "extract_js_redirect_for_test and absolute_redirect_for_test" do
      body = ~s(<script>window.location.href="/scrape.php?passkey=x";</script>)
      assert {:ok, "/scrape.php?passkey=x"} = Tracker.extract_js_redirect_for_test(body)

      assert Tracker.absolute_redirect_for_test(
               "http://127.0.0.1:6969/announce?foo=bar",
               "/scrape.php"
             ) == "http://127.0.0.1:6969/scrape.php"
    end

    test "request! follows one HTML/JS redirect hop to a bencoded announce body" do
      hash = :crypto.strong_rand_bytes(20)
      peers_bin = <<10, 0, 0, 1, 9001::16>>

      bencode =
        Bento.encode!(%{
          "interval" => 300,
          "complete" => 4,
          "incomplete" => 6,
          "peers" => peers_bin
        })

      redirect_html =
        ~s(<html><body><script>window.location.href="/real-announce";</script></body></html>)

      {port, _pid} =
        start_step_http_tracker([
          {200, redirect_html, [{"Content-Type", "text/html; charset=utf-8"}]},
          {200, bencode}
        ])

      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Response{interval: 300, complete: 4, incomplete: 6, peers: [%Peer{} = peer]} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/gate",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )

      assert peer.ip == {10, 0, 0, 1}
      assert peer.port == 9001
    end

    test "request! returns non_bencoded_response when redirect target is still HTML" do
      hash = :crypto.strong_rand_bytes(20)

      redirect_html =
        ~s(<html><script>window.location.href="/still-html";</script></html>)

      still_html = ~s(<html><p>no peers here</p></html>)

      {port, _pid} =
        start_step_http_tracker([
          {200, redirect_html},
          {200, still_html, [{"Content-Type", "text/html"}]}
        ])

      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: :non_bencoded_response, retry_in: "never"} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/gate",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "request! does not follow a second JS redirect (one hop max)" do
      hash = :crypto.strong_rand_bytes(20)

      hop1 = ~s(<html><script>window.location.href="/hop2";</script></html>)
      hop2 = ~s(<html><script>window.location.href="/hop3";</script></html>)

      {port, _pid} =
        start_step_http_tracker([
          {200, hop1},
          {200, hop2}
        ])

      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: :non_bencoded_response, retry_in: "never"} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/gate",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "request! maps redirect target HTTP errors through decode_http_error_response" do
      hash = :crypto.strong_rand_bytes(20)

      redirect_html =
        ~s(<html><script>window.location.href="/overload";</script></html>)

      failure =
        Bento.encode!(%{
          "failure reason" => "Overloaded",
          "retry in" => 3
        })

      {port, _pid} =
        start_step_http_tracker([
          {200, redirect_html},
          {503, failure}
        ])

      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: "Overloaded", retry_in: 180} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/gate",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "request! returns non_bencoded_response for HTML without a JS redirect" do
      hash = :crypto.strong_rand_bytes(20)
      {port, _pid} = start_http_tracker(fn _req -> {200, "<html>login required</html>"} end)
      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: :non_bencoded_response, retry_in: "never"} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "request! returns http_status when a non-2xx body is not bencoded" do
      hash = :crypto.strong_rand_bytes(20)
      {port, _pid} = start_http_tracker(fn _req -> {502, "bad gateway"} end)
      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: {:http_status, 502}} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "request! returns http_status when non-2xx carries a success-shaped bencode map" do
      hash = :crypto.strong_rand_bytes(20)
      body = Bento.encode!(%{"interval" => 60, "peers" => <<>>})
      {port, _pid} = start_http_tracker(fn _req -> {418, body} end)
      stats = [uploaded: 0, downloaded: 0, left: 16_384, event: Torrent.started()]

      assert %Error{reason: {:http_status, 418}} =
               Tracker.request!(
                 "http://127.0.0.1:#{port}/announce",
                 hash,
                 stats,
                 http_timeout_ms: 5_000
               )
    end

    test "scrape/2 decodes loopback HTTP scrape response" do
      hash = :crypto.strong_rand_bytes(20)

      body =
        Bento.encode!(%{
          "files" => %{
            hash => %{"complete" => 2, "incomplete" => 3, "downloaded" => 4}
          }
        })

      {port, _pid} = start_http_tracker(fn _req -> {200, body} end)

      assert %{seeders: 2, leechers: 3, completed: 4} =
               Tracker.scrape("http://127.0.0.1:#{port}/announce", hash)
    end

    test "scrape/2 preserves a private passkey and appends info_hash with an ampersand" do
      hash = :crypto.strong_rand_bytes(20)
      test_pid = self()

      body =
        Bento.encode!(%{
          "files" => %{
            hash => %{"complete" => 2, "incomplete" => 3, "downloaded" => 4}
          }
        })

      {port, _pid} =
        start_http_tracker(fn request ->
          send(test_pid, {:scrape_request, request})
          {200, body}
        end)

      assert %{seeders: 2, leechers: 3, completed: 4} =
               Tracker.scrape(
                 "http://127.0.0.1:#{port}/announce?passkey=private-token",
                 hash
               )

      expected_query =
        "passkey=private-token&" <> URI.encode_query(%{"info_hash" => hash})

      assert_receive {:scrape_request, request}
      assert request =~ "GET /scrape?#{expected_query} HTTP/1.1"
    end

    test "scrape/2 maps non-2xx HTTP scrape bodies through decode_http_error_response" do
      hash = :crypto.strong_rand_bytes(20)

      body =
        Bento.encode!(%{
          "failure reason" => "scrape disabled",
          "retry in" => 2
        })

      {port, _pid} = start_http_tracker(fn _req -> {403, body} end)

      assert %Error{reason: "scrape disabled", retry_in: 120} =
               Tracker.scrape("http://127.0.0.1:#{port}/announce", hash)
    end

    test "scrape/2 returns scrape_invalid_response for malformed 2xx scrape bodies" do
      hash = :crypto.strong_rand_bytes(20)
      {port, _pid} = start_http_tracker(fn _req -> {200, "plain text"} end)

      assert %Error{reason: :scrape_invalid_response} =
               Tracker.scrape("http://127.0.0.1:#{port}/announce", hash)
    end

    test "scrape/2 returns HTTP client error quickly on unreachable loopback port" do
      hash = :crypto.strong_rand_bytes(20)
      started = System.monotonic_time(:millisecond)

      assert %Error{} = Tracker.scrape("http://127.0.0.1:1/announce", hash)

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 20_000
    end
  end

  describe "odd tracker replies are classified, never a bare :badarg" do
    # The 2026-10 `tracker.openbittorrent.com` warnings: our own DNS lookup of
    # the host failed (so we announced on both families), Hackney resolved only
    # an A record, and the IPv6-bound announce dialled an IPv4 address.
    # gen_tcp:connect/3 exits with `badarg` for a source/destination family
    # mismatch, which HTTPoison surfaced as `{:error, %HTTPoison.Error{reason:
    # :badarg}}`: a path the earlier DNS-dead fix did not cover.
    test "an IPv6-bound announce to an IPv4 tracker address is a family mismatch" do
      {port, _pid} = start_http_tracker(fn _req -> {200, "d8:intervali60ee"} end)

      assert %Error{reason: {:bind_family_mismatch, :inet6}, retry_in: nil} =
               Tracker.http_announce_for_test(
                 "http://127.0.0.1:#{port}/announce",
                 :inet6,
                 {0, 0, 0, 0, 0, 0, 0, 1},
                 http_timeout_ms: 5_000
               )
    end

    test "the mismatch is an expected, debug-level failure" do
      assert PeerDiscovery.Announce.expected_tracker_failure_reason?(
               {:bind_family_mismatch, :inet6}
             )
    end

    test "merge never lets the family-mismatch artefact mask the real error" do
      mismatch = %Error{reason: {:bind_family_mismatch, :inet6}}
      real = %Error{reason: {:http_status, 403}}

      # The IPv6 result is prepended last, so it is first in the list.
      assert %Error{reason: {:http_status, 403}} =
               Tracker.merge_http_announces_for_test([mismatch, real])

      # ...and with only the artefact available it is still reported.
      assert %Error{reason: {:bind_family_mismatch, :inet6}} =
               Tracker.merge_http_announces_for_test([mismatch])
    end

    test "an HTML 403 from a WAF is an http_status error" do
      {port, _pid} =
        start_http_tracker(fn _req ->
          {403, "<html><body><h1>403 Forbidden</h1></body></html>",
           [{"content-type", "text/html"}]}
        end)

      assert %Error{reason: {:http_status, 403}} = announce_loopback(port)
    end

    test "a redirect is an http_status error, not followed blindly" do
      {port, _pid} =
        start_http_tracker(fn _req ->
          {301, "", [{"location", "https://tracker.example.invalid/announce"}]}
        end)

      assert %Error{reason: {:http_status, 301}} = announce_loopback(port)
    end

    test "a 200 HTML page is a permanent non-bencoded error" do
      {port, _pid} = start_http_tracker(fn _req -> {200, "<html>welcome</html>"} end)

      assert %Error{reason: :non_bencoded_response, retry_in: "never"} =
               announce_loopback(port)
    end

    test "a gzip-compressed bencoded body is decompressed" do
      body =
        %{"interval" => 90, "peers" => <<1, 2, 3, 4, 6881::16>>}
        |> Bento.encode!()
        |> :zlib.gzip()

      {port, _pid} = start_http_tracker(fn _req -> {200, body} end)

      assert %Response{interval: 90, peers: [%Peer{ip: {1, 2, 3, 4}, port: 6881}]} =
               announce_loopback(port)
    end

    test "a gzip body that inflates past the cap is rejected" do
      body =
        %{"interval" => 90, "peers" => <<>>, "padding" => :binary.copy("a", 5 * 1024 * 1024)}
        |> Bento.encode!()
        |> :zlib.gzip()

      {port, _pid} = start_http_tracker(fn _req -> {200, body} end)

      assert %Error{reason: :non_bencoded_response} = announce_loopback(port)
    end

    test "a bencoded value that is not a dictionary carries evidence" do
      for {body, kind} <- [{"i5e", "an integer"}, {"le", "a list"}, {"3:abc", "a string"}] do
        {port, _pid} = start_http_tracker(fn _req -> {200, body} end)

        assert %Error{reason: {:bad_response, message}} = announce_loopback(port)
        assert message =~ kind
      end
    end

    test "a truncated body (Content-Length larger than what was sent) is classified" do
      port =
        start_raw_tracker(
          "HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\nd8:interval"
        )

      assert %Error{reason: reason} = announce_loopback(port)
      refute reason == :badarg
    end

    test "nonsensical interval and count fields fall back to safe values" do
      assert %Response{interval: 1800, min_interval: nil, complete: 0, incomplete: 0} =
               Tracker.decode_http_response_for_test(%{
                 "interval" => "abc",
                 "min interval" => -1,
                 "complete" => "many",
                 "incomplete" => -3
               })

      assert %Response{interval: 1800} =
               Tracker.decode_http_response_for_test(%{"interval" => -5})
    end

    test "dictionary peers with a bad port are dropped" do
      peers = [
        %{"ip" => "203.0.113.1", "port" => "6881"},
        %{"ip" => "203.0.113.2", "port" => 70_000},
        %{"ip" => "203.0.113.3", "port" => 6881}
      ]

      assert %Response{peers: [%Peer{ip: {203, 0, 113, 3}, port: 6881}]} =
               Tracker.decode_http_response_for_test(%{"interval" => 60, "peers" => peers})
    end
  end

  describe "resolve_hosts/1 and expected_dns_failure?/1" do
    test "resolve_hosts returns localhost addresses without DNS" do
      assert {:ok, hosts} = Tracker.resolve_hosts("localhost")
      assert Enum.all?(hosts, fn {_ip, family} -> family in [:inet, :inet6] end)
      assert Enum.all?(hosts, fn {ip, _family} -> Acceptor.loopback_ip?(ip) end)
    end

    test "expected_dns_failure? recognizes common dead-tracker reasons" do
      assert Tracker.expected_dns_failure?(:nxdomain)
      assert Tracker.expected_dns_failure?({:nxdomain, ~c"dead.example"})
      refute Tracker.expected_dns_failure?(:bad_response)
    end
  end

  defp announce_loopback(port) do
    Tracker.http_announce_for_test("http://127.0.0.1:#{port}/announce", :inet, nil,
      http_timeout_ms: 5_000
    )
  end

  # Serves one verbatim response (no Content-Length bookkeeping) and then closes,
  # so a test can send a lying Content-Length.
  defp start_raw_tracker(raw_response) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)
        :ok = :gen_tcp.send(socket, raw_response)
        :gen_tcp.close(socket)
        :gen_tcp.close(listen)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp start_http_tracker(responder) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn(fn ->
        serve_http(listen, responder)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    {port, pid}
  end

  defp start_step_http_tracker(steps) when is_list(steps) do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    responder = fn request ->
      idx = Agent.get_and_update(agent, fn n -> {n, n + 1} end)
      step = Enum.at(steps, idx) || List.last(steps)
      normalize_http_step(step, request)
    end

    {port, pid} = start_http_tracker(responder)

    # `Process.alive?` then `Agent.stop` is a TOCTOU: the agent can exit in the
    # window between them and the `:noproc` exit fails the test from inside
    # `on_exit`. `safe_stop/2` treats "already gone" as the success it is.
    on_exit(fn -> TestSupport.Sync.safe_stop(agent, 1_000) end)

    {port, pid}
  end

  defp normalize_http_step({code, body}, _request), do: {code, body, []}
  defp normalize_http_step({code, body, headers}, _request), do: {code, body, headers}

  defp serve_http(listen, responder) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> handle_http_client(socket, responder) end)
        serve_http(listen, responder)

      {:error, _} ->
        :ok
    end
  end

  defp handle_http_client(socket, responder) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, request} ->
        {code, body, headers} =
          case responder.(request) do
            {c, b} -> {c, b, []}
            {c, b, h} -> {c, b, h}
          end

        status = if code == 200, do: "200 OK", else: "#{code} Error"

        header_lines =
          for {name, value} <- headers do
            "#{name}: #{value}\r\n"
          end

        response =
          [
            "HTTP/1.1 #{status}\r\n",
            header_lines,
            "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
            body
          ]
          |> IO.iodata_to_binary()

        :gen_tcp.send(socket, response)

      {:error, _} ->
        :ok
    end

    :gen_tcp.close(socket)
  end
end
