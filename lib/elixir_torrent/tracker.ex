defmodule Tracker do
  @moduledoc """
  HTTP and UDP (BEP 15) tracker announce/scrape client with multi-homed source IP selection.
  """

  alias __MODULE__.{Error, Fanout, Response, UDP}

  require Logger

  @type connection_id :: <<_::64>>
  @type announce :: binary()
  @type stats :: :auto | keyword()
  @type scrape_stats :: UDP.scrape_stats()
  # Everything the BEP 7 source bind needs to know about an HTTP tracker: one
  # destination address per family, the port, and whether the tracker resolved
  # only to loopback.
  @type dest_ctx ::
          {%{optional(:inet | :inet6) => :inet.ip_address()}, :inet.port_number(), boolean()}
  @type scrape_result :: %{
          seeders: non_neg_integer(),
          leechers: non_neg_integer(),
          completed: non_neg_integer()
        }

  # BEP-friendly HTTP/UDP budget at swarm target — keep-alive reuse and full BEP 15
  # retransmit ladder (15 * 2^n s, up to ~127 min) for healthy trackers.
  @timeout 5 * 60 * 1_000
  # Under swarm target (CGNAT peer scarcity): a single dead tier-0 host must not
  # park the parallel batch for 5 min (HTTP) or minutes of UDP backoff while
  # higher tiers sit unused — fail fast and let Announce hop tiers.
  @under_target_http_timeout_ms 15_000
  @under_target_udp_max_attempts 0

  # in seconds
  @spec default_interval() :: pos_integer()
  def default_interval, do: 30 * 60

  # Fallback re-announce delay after a tracker error that carried no explicit
  # `retry_in` hint. Kept short (5 min) so transient outages — DNS blip, tracker
  # restart, brief 5xx — recover quickly instead of stalling the swarm for half
  # an hour. Trackers that want us to back off longer already say so via
  # `retry_in`, `min_interval`, or `retry_in: "never"` (permanent disable).
  @spec default_failure_interval() :: pos_integer()
  def default_failure_interval, do: 5 * 60

  # Seconds to wait before re-announcing after `:model_not_ready` (see
  # `model_not_ready_error/0`). The torrent's `Torrent.Model` row appears within
  # milliseconds of start, so a few seconds is enough; the 5-minute failure
  # interval would bench a perfectly healthy tracker for no reason.
  @model_not_ready_retry_sec 5

  # The first announce of a torrent can fire before its `Torrent.Model` row (the
  # uploaded/downloaded/left/event counters every announce must carry — BEP 3 /
  # BEP 15) exists. Without counters we cannot build a valid request, so we send
  # nothing on the wire. That is OUR readiness problem, not the tracker's
  # fault: report it as a classified, short-retry error instead of `nil`, which
  # Announce used to treat as an "unexpected reply" and answer with a 5-minute
  # penalty plus a warning for every tracker of the torrent at once.
  @spec model_not_ready_error() :: Error.t()
  def model_not_ready_error,
    do: %Error{reason: :model_not_ready, retry_in: @model_not_ready_retry_sec}

  # `announce_sources` replaces `Acceptor.announce_sources/0` for one request
  # (tests inject a synthetic address list through it) and `source_grace_ms`
  # the `Tracker.Fanout` grace window; `source_role` is set internally on the
  # requests a multi-homed announce adds.
  @type request_opts :: [
          max_udp_attempts: 0..8,
          http_timeout_ms: pos_integer(),
          announce_sources: Acceptor.announce_sources(),
          source_grace_ms: non_neg_integer(),
          source_role: Fanout.role()
        ]

  # One announce of a multi-homed request: who it is for (`:primary` is the
  # announce the engine always made, `:secondary` one BEP 7 adds per further
  # local address), the family, the tracker address (`nil` when the HTTP path
  # did not resolve it) and the source to bind (`nil` = let the route choose).
  @type source_job ::
          {Fanout.role(), :inet | :inet6, :inet.ip_address() | nil, :inet.ip_address() | nil}

  # What a `source_result` log line names: the tracker, and a thunk for the
  # event so that it is only worked out when debug logging is on.
  @type log_label :: {String.t(), (-> String.t())}

  @doc false
  @spec fast_fail_request_opts() :: request_opts()
  def fast_fail_request_opts do
    [
      http_timeout_ms: @under_target_http_timeout_ms,
      max_udp_attempts: @under_target_udp_max_attempts
    ]
  end

  @spec request!(binary(), Torrent.hash(), stats() | :auto, request_opts()) ::
          Response.t() | Error.t() | none()
  def request!(announce, hash, stats \\ :auto, opts \\ [])

  def request!(<<"http", _::binary>> = announce, hash, stats, opts) do
    case resolve_stats(hash, stats) do
      {:ok, {uploaded, downloaded, left, event}} ->
        do_http_request!(announce, hash, uploaded, downloaded, left, event, opts)

      :skip ->
        Logger.debug(
          "[tracker_announce] deferred hash=#{Torrent.hex_encoded_hash(hash)} reason=model_not_ready"
        )

        model_not_ready_error()
    end
  end

  def request!(<<"udp:", _::binary>> = announce, hash, stats, opts) do
    # BEP 15: optional path after host:port is ignored for UDP trackers.
    with {:ok, host, port} <- parse_udp_tracker_endpoint(announce) do
      udp_announce_responses(host, port, hash, stats, opts)
    end
  end

  # `wss://` (WebTorrent) and anything else we do not speak. "never" drops the URL
  # for the session with one debug line, as for a tracker whose name is dead.
  def request!(_announce, _hash, _stats, _opts),
    do: %Error{reason: :unsupported_scheme, retry_in: "never"}

  @spec parse_udp_tracker_endpoint(binary()) ::
          {:ok, String.t(), :inet.port_number()} | {:error, String.t(), term()}
  defp parse_udp_tracker_endpoint(announce) do
    %URI{port: port, host: host} =
      announce
      |> URI.parse()
      |> Map.update!(:port, &if(&1, do: &1, else: 6969))

    {:ok, host, port}
  end

  @spec udp_announce_responses(
          String.t(),
          :inet.port_number(),
          Torrent.hash(),
          stats(),
          request_opts()
        ) :: Response.t() | Error.t()
  defp udp_announce_responses(host, port, hash, stats, opts) do
    case resolve_hosts(host) do
      {:ok, hosts} ->
        sources = announce_sources(opts)

        hosts
        |> Enum.filter(&udp_announceable?(&1, sources))
        |> Enum.map(&udp_source_jobs(&1, sources, port))
        |> order_source_jobs()
        |> run_source_jobs(
          {"udp://#{host}:#{port}", fn -> event_label(hash, stats) end},
          hash,
          opts,
          fn job ->
            udp_announce_job(job, port, hash, stats, opts)
          end
        )
        |> Enum.map(&elem(&1, 1))
        |> merge_http_announces()

      {:error, reason} ->
        # resolve_hosts failures are DNS-class (:nxdomain / timeout / …). Dead
        # public UDP trackers are the common case — BEP 12 already hops tiers.
        # Debug only (same policy as PeerDiscovery.Announce expected failures).
        Logger.debug("UDP tracker DNS resolution failed host=#{host} reason=#{inspect(reason)}")

        %Error{reason: {:dns, host, reason}, retry_in: "never"}
    end
  end

  # A tracker address is announceable when we hold a source address of its
  # family to bind — or when it is loopback, which needs no source of ours at
  # all and would otherwise be skipped on a machine that is offline or has no
  # global address of that family.
  @spec udp_announceable?({:inet.ip_address(), :inet | :inet6}, Acceptor.announce_sources()) ::
          boolean()
  defp udp_announceable?({ip, family}, sources),
    do: Acceptor.loopback_ip?(ip) or primary_source(sources, family) != nil

  # BEP 7 wants the tracker to see the datagram arrive from the address we
  # announce, but a bound source is only valid if the route to *this*
  # destination leaves through an interface that owns it. For the primary
  # address `announce_source_ip/3` asks the routing table (see `Acceptor`); it
  # drops the bind for loopback and swaps in the routed address when our
  # preferred one lives on an interface that does not reach the tracker (VPN,
  # second NIC, tethering). Every further address of the family is added by
  # `secondary_source_jobs/5`.
  @spec udp_source_jobs(
          {:inet.ip_address(), :inet | :inet6},
          Acceptor.announce_sources(),
          :inet.port_number()
        ) :: [source_job()]
  defp udp_source_jobs({ip, family}, sources, port) do
    source_ip = Acceptor.announce_source_ip(ip, port, primary_source(sources, family))

    [
      {:primary, family, ip, source_ip}
      | secondary_source_jobs(family, ip, port, source_ip, extra_sources(sources, family))
    ]
  end

  @spec udp_announce_job(
          source_job(),
          :inet.port_number(),
          Torrent.hash(),
          stats(),
          request_opts()
        ) :: Response.t() | Error.t()
  defp udp_announce_job({:primary, family, ip, source_ip}, port, hash, stats, opts) do
    source_ip
    |> udp_announce_bound({ip, family}, port, hash, stats, opts)
    |> retry_unbound_source(source_ip, fn ->
      udp_announce_bound(nil, {ip, family}, port, hash, stats, opts)
    end)
  end

  # No unbound retry for an added source: unbound is the primary's route, which
  # the primary job already announces from. Retrying would send the same event
  # twice from one address.
  defp udp_announce_job({:secondary, family, ip, source_ip}, port, hash, stats, opts) do
    udp_announce_bound(
      source_ip,
      {ip, family},
      port,
      hash,
      stats,
      Keyword.put(opts, :source_role, :secondary)
    )
  end

  # ---------------------------------------------------------------------------
  # BEP 7 multi-homed announce
  #
  # Each tracker address gets one announce per local source: the primary
  # address of the family (exactly the announce made before multi-homing) plus
  # one per further eligible address from `Acceptor.announce_sources/0`. Every
  # source is a separate peer endpoint to the tracker, so each one carries the
  # request's event (`started`/`completed`/`stopped`) once — a `stopped` that
  # skipped an address would leave it listed until the tracker times it out.
  # Two sources that would leave from the same address are one source: the
  # tracker cannot tell them apart, and the event would reach it twice.
  # Whatever the source count, `PeerDiscovery.Announce` sees one merged result
  # per tracker URL, so its event bookkeeping, BEP 31 retry/cooldown and BEP 12
  # tier logic run once per tracker, as before.
  # ---------------------------------------------------------------------------

  @spec announce_sources(request_opts()) :: Acceptor.announce_sources()
  defp announce_sources(opts) do
    case Keyword.fetch(opts, :announce_sources) do
      {:ok, %{} = sources} -> Map.merge(%{inet: [], inet6: []}, sources)
      :error -> Acceptor.announce_sources()
    end
  end

  @spec primary_source(Acceptor.announce_sources(), :inet | :inet6) :: :inet.ip_address() | nil
  defp primary_source(sources, family), do: List.first(Map.get(sources, family, []))

  @spec extra_sources(Acceptor.announce_sources(), :inet | :inet6) :: [:inet.ip_address()]
  defp extra_sources(sources, family), do: Enum.drop(Map.get(sources, family, []), 1)

  # An added source is announced only to a resolved tracker address it has a
  # route to (`Acceptor.source_reaches?/3`, no packet sent), and only when it
  # would not leave from the address the primary job already uses. An
  # unbound primary leaves from whatever the route picks; ask the route which
  # address that is, so a source equal to it is not announced twice.
  @spec secondary_source_jobs(
          :inet | :inet6,
          :inet.ip_address() | nil,
          :inet.port_number(),
          :inet.ip_address() | nil,
          [:inet.ip_address()]
        ) :: [source_job()]
  defp secondary_source_jobs(_family, nil, _port, _primary_source, _extras), do: []
  defp secondary_source_jobs(_family, _dest, _port, _primary_source, []), do: []

  defp secondary_source_jobs(family, dest, port, primary_source, extras) do
    taken = primary_source || Acceptor.route_source_ip(dest, port)

    extras
    |> Enum.reject(&(&1 == taken))
    |> Enum.uniq()
    |> Enum.filter(&Acceptor.source_reaches?(&1, dest, port))
    |> Enum.map(&{:secondary, family, dest, &1})
  end

  # Primaries first, in the order they were always sent; secondaries after.
  # `merge_http_announces/1` prefers the first error when every announce
  # failed, and a primary's error is the tracker's real answer, so callers
  # merge the primaries' results ahead of the secondaries'.
  @spec order_source_jobs([[source_job()]]) :: [source_job()]
  defp order_source_jobs(jobs_per_dest) do
    {primaries, secondaries} =
      jobs_per_dest
      |> List.flatten()
      |> Enum.split_with(&match?({:primary, _family, _dest, _source}, &1))

    primaries ++ secondaries
  end

  # A single-homed host (no secondary job) runs its announces one after
  # another, exactly as before multi-homing. Otherwise `Tracker.Fanout` runs
  # them concurrently, so a dead source never holds back the others.
  @spec run_source_jobs(
          [source_job()],
          log_label(),
          Torrent.hash(),
          request_opts(),
          (source_job() -> Response.t() | Error.t())
        ) :: [{source_job(), Response.t() | Error.t()}]
  defp run_source_jobs(jobs, tracker, hash, opts, fun) do
    results =
      if Enum.all?(jobs, &match?({:primary, _family, _dest, _source}, &1)) do
        Enum.map(jobs, fun)
      else
        Fanout.run(Enum.map(jobs, &{elem(&1, 0), &1}), fun, fanout_opts(opts))
      end

    pairs = Enum.zip(jobs, results)
    log_source_results(pairs, tracker, hash)
    pairs
  end

  # A malformed setting falls back to the default: a concurrency of 0 would
  # start nothing and wait forever.
  @spec fanout_opts(request_opts()) :: keyword()
  defp fanout_opts(opts) do
    config = Application.get_env(:elixir_torrent, :tracker, [])
    max_concurrency = Keyword.get(config, :max_concurrent_source_announces)
    grace_ms = Keyword.get(opts, :source_grace_ms, Keyword.get(config, :source_grace_ms))

    [
      max_concurrency:
        if(is_integer(max_concurrency) and max_concurrency >= 1,
          do: max_concurrency,
          else: Fanout.default_max_concurrency()
        ),
      grace_ms:
        if(is_integer(grace_ms) and grace_ms >= 0, do: grace_ms, else: Fanout.default_grace_ms())
    ]
  end

  # One debug line per source announce: the evidence for "which addresses did
  # this announce leave from", on a single- and a multi-homed host alike.
  @spec log_source_results(
          [{source_job(), Response.t() | Error.t()}],
          log_label(),
          Torrent.hash()
        ) :: :ok
  defp log_source_results(pairs, {tracker, event}, hash) do
    Enum.each(pairs, fn {{role, family, dest, source}, result} ->
      Logger.debug(fn ->
        "[tracker_announce] source_result hash=#{Torrent.hex_encoded_hash(hash)} tracker=#{tracker} event=#{event.()} dest=#{format_dest(dest)} family=#{family} role=#{role} source=#{format_source(source)} #{format_source_result(result)}"
      end)
    end)
  end

  # For the log only. An `:auto` request reads its event from the model per
  # announce; read it once more here rather than thread it back out.
  @spec event_label(Torrent.hash(), stats()) :: String.t()
  defp event_label(hash, stats) do
    case resolve_stats(hash, stats) do
      {:ok, {_uploaded, _downloaded, _left, event}} -> event_name(event)
      :skip -> "unknown"
    end
  end

  @spec event_name(0..3) :: String.t()
  defp event_name(event), do: Torrent.event_to_string(event) || "none"

  @spec format_dest(:inet.ip_address() | nil) :: String.t()
  defp format_dest(nil), do: "unresolved"
  defp format_dest(ip), do: Acceptor.format_ip(ip)

  @spec format_source_result(Response.t() | Error.t()) :: String.t()
  defp format_source_result(%Response{peers: peers}), do: "result=ok peers=#{length(peers)}"
  defp format_source_result(%Error{reason: reason}), do: "result=error reason=#{inspect(reason)}"

  @spec udp_announce_bound(
          :inet.ip_address() | nil,
          {:inet.ip_address(), :inet | :inet6},
          :inet.port_number(),
          Torrent.hash(),
          stats(),
          request_opts()
        ) :: Response.t() | Error.t()
  defp udp_announce_bound(source_ip, {ip, family}, port, hash, stats, opts) do
    case Acceptor.open_udp(family, source_ip) do
      {:ok, socket} ->
        try do
          with_connection_id(
            socket,
            ip,
            port,
            fn id -> udp_announce(socket, ip, port, id, hash, stats, family, opts) end,
            opts
          )
        after
          :gen_udp.close(socket)
        end

      :error ->
        %Error{reason: {:no_udp_socket, family}}
    end
  end

  # Re-run an announce with no source bind when the stack rejected the bind.
  #
  # `Acceptor.announce_source_ip/3` already picks the source from the route, but
  # the route it probed can be stale by the time the announce runs (a VPN coming
  # up between the two), and the HTTP path only knows the addresses *we*
  # resolved, not the one Hackney finally dials. Windows answers a bind that
  # does not belong to the outgoing interface with `:eaddrnotavail`
  # (WSAEADDRNOTAVAIL, 10049); losing the announce means losing every tracker
  # peer, so retry once unbound. BEP 7 degrades to "whatever source the route
  # picks" — which is still the address the tracker records for us.
  @doc false
  @spec retry_unbound_source(
          Response.t() | Error.t(),
          :inet.ip_address() | nil,
          (-> Response.t() | Error.t())
        ) :: Response.t() | Error.t()
  def retry_unbound_source(result, nil, _retry), do: result

  def retry_unbound_source(result, source, retry) when is_function(retry, 0) do
    if bind_rejected?(result) do
      Logger.debug(
        "[tracker_announce] source_bind_rejected source=#{Acceptor.format_ip(source)} retry=unbound"
      )

      retry.()
    else
      result
    end
  end

  @doc false
  @spec bind_rejected?(term()) :: boolean()
  def bind_rejected?(%Error{reason: reason}), do: bind_rejected_reason?(reason)
  def bind_rejected?(_result), do: false

  # `:eaddrnotavail` is the strong-host refusal itself; `{:no_udp_socket, _}` is
  # the same refusal one layer earlier, when the bind failed at `open`.
  @spec bind_rejected_reason?(term()) :: boolean()
  defp bind_rejected_reason?(:eaddrnotavail), do: true
  defp bind_rejected_reason?({:eaddrnotavail, _detail}), do: true
  defp bind_rejected_reason?({:no_udp_socket, _family}), do: true
  defp bind_rejected_reason?(_reason), do: false

  @doc false
  @spec request_with_event!(binary(), Torrent.hash(), request_opts()) ::
          {0..3 | nil, Response.t() | Error.t()}
  def request_with_event!(announce, hash, opts \\ []) do
    case resolve_stats(hash, :auto) do
      {:ok, {uploaded, downloaded, left, event}} ->
        stats = [
          uploaded: uploaded,
          downloaded: downloaded,
          left: left,
          event: event
        ]

        {event, request!(announce, hash, stats, opts)}

      # No event to report: the model row isn't there yet (see
      # `model_not_ready_error/0`), so no request went out.
      :skip ->
        {nil, model_not_ready_error()}
    end
  end

  @doc false
  @spec expected_dns_failure?(term()) :: boolean()
  def expected_dns_failure?(reason)
      when reason in [:nxdomain, :timeout, :econnrefused, :ehostunreach, :enetunreach],
      do: true

  def expected_dns_failure?({:nxdomain, _}), do: true
  def expected_dns_failure?(_), do: false

  @scrape_http_timeout_ms 15_000
  @scrape_udp_max_attempts 2

  @doc """
  BEP 48 § Scrape convention — query `{seeders, leechers, completed}` for a single
  info_hash from either an HTTP or UDP tracker announce URL.

  Returns `%{seeders: n, leechers: n, completed: n}` on success, or
  `%Tracker.Error{}` on any failure (network, tracker doesn't support scrape,
  URL not scrapeable per BEP 48, etc). Never raises. Used by
  `PeerDiscovery.Announce` to detect dead-swarm trackers cheaply (no announce
  side-effect, no numwant peers to parse) so we can skip them next announce
  cycle instead of hammering them every 30 s while under swarm target.
  """
  @spec scrape(announce(), Torrent.hash()) :: scrape_result() | Error.t()
  def scrape(<<"http", _::binary>> = announce, hash) do
    case http_scrape_url(announce) do
      {:ok, base_url} -> do_http_scrape(base_url, hash)
      :not_scrapeable -> %Error{reason: :not_scrapeable, retry_in: "never"}
    end
  end

  def scrape(<<"udp:", _::binary>> = announce, hash) do
    %URI{port: port, host: host} =
      announce
      |> URI.parse()
      |> Map.update!(:port, &if(&1, do: &1, else: 6969))

    case resolve_hosts(host) do
      {:error, reason} ->
        %Error{reason: {:dns, host, reason}, retry_in: "never"}

      {:ok, hosts} ->
        v6_ok? = Acceptor.announcable_ipv6() != []

        hosts
        |> Enum.filter(fn {_ip, family} -> family != :inet6 or v6_ok? end)
        |> Enum.sort_by(&udp_scrape_family_rank/1)
        |> udp_scrape_hosts(port, hash)
    end
  end

  def scrape(_announce, _hash),
    do: %Error{reason: :not_scrapeable, retry_in: "never"}

  @spec udp_scrape_hosts(
          [{:inet.ip_address(), :inet | :inet6}],
          :inet.port_number(),
          Torrent.hash()
        ) :: scrape_result() | Error.t()
  defp udp_scrape_hosts([], _port, _hash),
    do: %Error{reason: :no_udp_socket}

  defp udp_scrape_hosts([{ip, family} | rest], port, hash) do
    case Acceptor.open_udp(family) do
      :error ->
        udp_scrape_hosts(rest, port, hash)

      {:ok, socket} ->
        try do
          finalize_udp_scrape_attempt(
            udp_scrape(socket, ip, port, [hash], max_udp_attempts: @scrape_udp_max_attempts),
            rest,
            port,
            hash
          )
        after
          :gen_udp.close(socket)
        end
    end
  end

  @spec finalize_udp_scrape_attempt(
          scrape_result() | Error.t() | map(),
          [{:inet.ip_address(), :inet | :inet6}],
          :inet.port_number(),
          Torrent.hash()
        ) :: scrape_result() | Error.t()
  defp finalize_udp_scrape_attempt(result, rest, port, hash) do
    case result do
      %Error{} when rest != [] ->
        udp_scrape_hosts(rest, port, hash)

      %Error{} = err ->
        err

      %{^hash => stats} ->
        Map.take(stats, [:seeders, :leechers, :completed])

      _ ->
        %Error{reason: :scrape_no_data}
    end
  end

  @spec udp_scrape_family_rank({:inet.ip_address(), :inet | :inet6}) :: 0 | 1
  defp udp_scrape_family_rank({_ip, :inet6}), do: 0
  defp udp_scrape_family_rank({_ip, :inet}), do: 1

  @spec scrape_hash_chunks(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          connection_id(),
          [Torrent.hash()],
          keyword()
        ) :: %{Torrent.hash() => scrape_stats()} | Error.t()
  defp scrape_hash_chunks(socket, ip, port, connection_id, hashes, opts) do
    result =
      hashes
      |> Enum.chunk_every(UDP.max_scrape_hashes())
      |> Enum.reduce_while(%{}, fn chunk, acc ->
        merge_udp_scrape_chunk(socket, ip, port, connection_id, chunk, opts, acc)
      end)

    case result do
      %Error{} = error -> error
      map -> map
    end
  end

  @spec merge_udp_scrape_chunk(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          connection_id(),
          [Torrent.hash()],
          keyword(),
          map()
        ) :: {:cont, map()} | {:halt, Error.t()}
  defp merge_udp_scrape_chunk(socket, ip, port, connection_id, chunk, opts, acc) do
    case do_udp_scrape(socket, ip, port, connection_id, chunk, opts) do
      {:ok, chunk_map} -> {:cont, Map.merge(acc, chunk_map)}
      %Error{} = error -> {:halt, error}
    end
  end

  @spec do_http_scrape(binary(), Torrent.hash()) :: scrape_result() | Error.t()
  defp do_http_scrape(base_url, hash) do
    info_hash_query = URI.encode_query(%{"info_hash" => hash})
    url = append_query(base_url, info_hash_query)
    http_opts = scrape_http_opts()

    try do
      url
      |> HTTPoison.get([], http_opts)
      |> decode_http_scrape_response(hash)
    rescue
      _e in [CaseClauseError] -> %Error{reason: :badarg}
    catch
      :exit, reason -> %Error{reason: reason}
      :error, :badarg -> %Error{reason: :badarg}
    end
  end

  @spec scrape_http_opts() :: keyword()
  defp scrape_http_opts do
    [
      timeout: @scrape_http_timeout_ms,
      recv_timeout: @scrape_http_timeout_ms,
      hackney: [pool: false]
    ]
  end

  @spec decode_http_scrape_response(
          {:ok, HTTPoison.Response.t()} | {:error, HTTPoison.Error.t()},
          Torrent.hash()
        ) :: scrape_result() | Error.t()
  defp decode_http_scrape_response(
         {:ok, %HTTPoison.Response{status_code: code, body: body}},
         hash
       )
       when code in 200..299 do
    decode_http_scrape_body(body, hash)
  end

  defp decode_http_scrape_response(
         {:ok, %HTTPoison.Response{status_code: code, body: body}},
         _hash
       ) do
    decode_http_error_response(body, code)
  end

  defp decode_http_scrape_response({:error, %HTTPoison.Error{reason: reason}}, _hash) do
    %Error{reason: reason}
  end

  @spec decode_http_scrape_body(binary(), Torrent.hash()) :: scrape_result() | Error.t()
  defp decode_http_scrape_body(body, hash) do
    case Bento.decode!(body) do
      %{"files" => files} when is_map(files) ->
        case Map.get(files, hash) do
          %{} = entry ->
            %{
              seeders: Map.get(entry, "complete", 0),
              leechers: Map.get(entry, "incomplete", 0),
              completed: Map.get(entry, "downloaded", 0)
            }

          _ ->
            %Error{reason: :scrape_no_data}
        end

      %{"failure reason" => reason} ->
        %Error{reason: reason}

      _ ->
        %Error{reason: :scrape_invalid_response}
    end
  rescue
    _ -> %Error{reason: :scrape_invalid_response}
  end

  @doc false
  @spec http_scrape_url(binary()) :: {:ok, binary()} | :not_scrapeable
  def http_scrape_url(announce) do
    uri = URI.parse(announce)
    path = uri.path || ""

    if Path.basename(path) == "announce" do
      new_path = String.replace_suffix(path, "announce", "scrape")
      {:ok, URI.to_string(%{uri | path: new_path})}
    else
      :not_scrapeable
    end
  end

  defp do_http_request!(announce, hash, uploaded, downloaded, left, event, opts) do
    query =
      build_http_announce_query(hash, uploaded, downloaded, left, event)
      |> URI.encode_query()

    url = append_query(announce, query)

    %{inet6_all: v6_all} = Acceptor.all_global_ips()
    sources = announce_sources(opts)
    {tracker_families, dest_ctx} = http_tracker_endpoints(announce)

    if sources.inet != [] or sources.inet6 != [] do
      Logger.debug(
        "[tracker_announce] http_endpoints hash=#{Torrent.hex_encoded_hash(hash)} ipv4=#{format_sources(sources.inet)} ipv6_announce=#{format_sources(sources.inet6)} ipv6_all=#{Enum.map_join(v6_all, ",", &Acceptor.format_ip/1)}"
      )
    end

    [:inet, :inet6]
    |> Enum.filter(&MapSet.member?(tracker_families, &1))
    |> Enum.map(&http_source_jobs(&1, sources, dest_ctx))
    |> order_source_jobs()
    |> run_source_jobs(
      {http_tracker_label(announce), fn -> event_name(event) end},
      hash,
      opts,
      fn job ->
        http_announce_job(job, url, opts)
      end
    )
    |> merge_http_source_results()
  end

  # The IPv4 announce has always gone out first and the merge has always seen
  # the IPv6 result first; keep both, then the secondaries.
  @spec merge_http_source_results([{source_job(), Response.t() | Error.t()}]) ::
          Response.t() | Error.t()
  defp merge_http_source_results(pairs) do
    {primaries, secondaries} =
      Enum.split_with(pairs, &match?({{:primary, _family, _dest, _source}, _result}, &1))

    (Enum.reverse(primaries) ++ secondaries)
    |> Enum.map(&elem(&1, 1))
    |> merge_http_announces()
  end

  @spec http_source_jobs(:inet | :inet6, Acceptor.announce_sources(), dest_ctx()) ::
          [source_job()]
  defp http_source_jobs(family, sources, {dests, port, _loopback?} = dest_ctx) do
    case primary_source(sources, family) do
      nil ->
        []

      primary ->
        dest = Map.get(dests, family)
        source = http_source_bind(dest_ctx, family, primary)

        [
          {:primary, family, dest, source}
          | secondary_source_jobs(family, dest, port, source, extra_sources(sources, family))
        ]
    end
  end

  @spec http_announce_job(source_job(), binary(), request_opts()) :: Response.t() | Error.t()
  defp http_announce_job({:primary, family, _dest, source}, url, opts),
    do: http_announce(url, family, source, opts)

  # As on UDP: an added source never retries unbound.
  defp http_announce_job({:secondary, family, _dest, source}, url, opts),
    do: http_announce_bound(url, family, source, opts)

  # Host and port only: the query of a private tracker carries its passkey.
  @spec http_tracker_label(binary()) :: String.t()
  defp http_tracker_label(announce) do
    case URI.parse(announce) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(host) ->
        "#{scheme}://#{host}:#{port}"

      _ ->
        "http"
    end
  end

  @spec format_sources([:inet.ip_address()]) :: String.t()
  defp format_sources([]), do: "none"
  defp format_sources(ips), do: Enum.map_join(ips, ",", &Acceptor.format_ip/1)

  @spec append_query(binary(), binary()) :: binary()
  defp append_query(url, encoded_query) do
    uri = URI.parse(url)

    query =
      case uri.query do
        nil -> encoded_query
        "" -> encoded_query
        existing -> existing <> "&" <> encoded_query
      end

    URI.to_string(%{uri | query: query})
  end

  # Returns the address families the tracker answers on, plus everything the
  # BEP 7 source bind needs about the destination: one address per family, the
  # port, and whether every address it resolved to is loopback. See
  # `http_hackney_opts/2` and `http_source_bind/3`.
  #
  # The per-family destination is the *first* address that family resolved to,
  # while Hackney does its own DNS and may dial a different one. Addresses of
  # one tracker host normally share a route, and `retry_unbound_source/3` is the
  # net for the case where they do not.
  @spec http_tracker_endpoints(binary()) :: {MapSet.t(:inet | :inet6), dest_ctx()}
  defp http_tracker_endpoints(announce) do
    port = http_tracker_port(announce)

    case URI.parse(announce).host do
      host when is_binary(host) -> resolved_tracker_endpoints(resolve_hosts(host), port)
      nil -> unresolved_tracker_endpoints(port)
    end
  end

  @spec resolved_tracker_endpoints(
          {:ok, [{:inet.ip_address(), :inet | :inet6}]} | {:error, term()},
          :inet.port_number()
        ) :: {MapSet.t(:inet | :inet6), dest_ctx()}
  defp resolved_tracker_endpoints({:ok, hosts}, port) do
    families =
      hosts
      |> Enum.map(&elem(&1, 1))
      |> MapSet.new()

    dests = Enum.reduce(hosts, %{}, fn {ip, family}, acc -> Map.put_new(acc, family, ip) end)
    loopback? = Enum.all?(hosts, fn {ip, _family} -> Acceptor.loopback_ip?(ip) end)

    {families, {dests, port, loopback?}}
  end

  defp resolved_tracker_endpoints({:error, _reason}, port),
    do: unresolved_tracker_endpoints(port)

  # No answer is no evidence: announce on both families and keep the BEP 7 bind,
  # since Hackney resolves the name itself.
  @spec unresolved_tracker_endpoints(:inet.port_number()) ::
          {MapSet.t(:inet | :inet6), dest_ctx()}
  defp unresolved_tracker_endpoints(port),
    do: {MapSet.new([:inet, :inet6]), {%{}, port, false}}

  # The address to bind for this announce. An unresolved destination (`nil`)
  # keeps the BEP 7 bind — there is nothing to route against, and Hackney will
  # resolve the name itself.
  @spec http_source_bind(dest_ctx(), :inet | :inet6, :inet.ip_address()) ::
          :inet.ip_address() | nil
  defp http_source_bind({_dests, _port, true}, _family, _ip), do: nil

  defp http_source_bind({dests, port, false}, family, ip),
    do: Acceptor.announce_source_ip(Map.get(dests, family), port, ip)

  # `URI.parse/1` fills the scheme default (80/443) when the announce URL omits
  # the port. The value only steers the route probe, never a packet.
  @spec http_tracker_port(binary()) :: :inet.port_number()
  defp http_tracker_port(announce) do
    case URI.parse(announce) do
      %URI{port: port} when is_integer(port) and port in 1..65_535 -> port
      _ -> 80
    end
  end

  @doc false
  @spec build_http_announce_query(
          Torrent.hash(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          0..3
        ) :: map()
  def build_http_announce_query(hash, uploaded, downloaded, left, event) do
    %{
      "info_hash" => hash,
      "peer_id" => Peer.id(),
      "port" => Acceptor.port(),
      "compact" => 1,
      "uploaded" => uploaded,
      "downloaded" => downloaded,
      "left" => left,
      "numwant" => numwant(left, event),
      "key" => Acceptor.key()
    }
    |> maybe_put_announce_param("event", Torrent.event_to_string(event))
  end

  @spec maybe_put_announce_param(map(), String.t(), binary() | nil) :: map()
  defp maybe_put_announce_param(query, _key, nil), do: query

  defp maybe_put_announce_param(query, key, value) when is_binary(value),
    do: Map.put(query, key, value)

  @spec with_connection_id(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          (connection_id() -> term()),
          request_opts()
        ) :: term()
  defp with_connection_id(socket, ip, port, fun, opts) when is_function(fun, 1) do
    case fetch_connection_id(socket, ip, port, opts) do
      {:ok, id} ->
        retry_on_expired_connection_id(socket, ip, port, fun, fun.(id), opts)

      %Error{} = error ->
        error
    end
  end

  # At swarm target, reuse cached connection_ids via ConnectionIds (45 s cap).
  # Under target, `fast_fail_request_opts/0` lowers `max_udp_attempts` so we
  # connect inline with one BEP 15 recv (~15 s) instead of waiting on the
  # shared ConnectionIds queue and full retransmit ladder.
  @spec fetch_connection_id(port(), :inet.ip_address(), :inet.port_number(), request_opts()) ::
          {:ok, connection_id()} | Error.t()
  defp fetch_connection_id(socket, ip, port, opts) do
    max_attempts = Keyword.get(opts, :max_udp_attempts, UDP.max_backoff_attempt())

    if max_attempts < UDP.max_backoff_attempt() do
      case udp_connect(socket, ip, port, opts) do
        <<_::64>> = id -> {:ok, id}
        %Error{} = error -> error
      end
    else
      case safe_connection_id(socket, ip, port) do
        {:ok, id} -> {:ok, id}
        %Error{} = error -> error
        :error -> %Error{reason: :connection_id_unavailable}
      end
    end
  end

  defp safe_connection_id(socket, ip, port) do
    PeerDiscovery.connection_id(socket, ip, port)
  catch
    :exit, reason ->
      %Error{reason: connection_id_exit_reason(reason), retry_in: 60}
  end

  defp connection_id_exit_reason(:timeout), do: :timeout
  defp connection_id_exit_reason({:timeout, _}), do: :timeout
  defp connection_id_exit_reason(reason), do: reason

  # BEP 15 § UDP connections — stale connection_id yields tracker error; invalidate and retry once.
  @spec retry_on_expired_connection_id(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          (connection_id() -> term()),
          term(),
          request_opts()
        ) :: term()
  defp retry_on_expired_connection_id(_socket, _ip, _port, _fun, result, _opts)
       when not is_struct(result, Error),
       do: result

  defp retry_on_expired_connection_id(socket, ip, port, fun, %Error{reason: reason} = error, opts) do
    if connection_id_expired?(reason) do
      :ok = PeerDiscovery.invalidate_connection_id(socket, ip, port)

      case fetch_connection_id(socket, ip, port, opts) do
        {:ok, id} -> fun.(id)
        other -> other
      end
    else
      error
    end
  end

  @spec connection_id_expired?(term()) :: boolean()
  defp connection_id_expired?(reason) when is_binary(reason) do
    down = String.downcase(reason)
    String.contains?(down, "connection id") or String.contains?(down, "expired")
  end

  defp connection_id_expired?(_), do: false

  # `source == nil` from here down means "no source bind"; the diagnostics
  # render it as `auto` rather than printing an address the socket is not using.
  @spec http_announce(binary(), :inet | :inet6, :inet.ip_address() | nil, request_opts()) ::
          Response.t() | Error.t()
  defp http_announce(url, family, source, opts) do
    url
    |> http_announce_bound(family, source, opts)
    |> retry_unbound_source(source, fn -> http_announce_bound(url, family, nil, opts) end)
  end

  @spec http_announce_bound(binary(), :inet | :inet6, :inet.ip_address() | nil, request_opts()) ::
          Response.t() | Error.t()
  defp http_announce_bound(url, family, source, opts) do
    http_opts = announce_http_opts(family, source, opts)

    try do
      url
      |> HTTPoison.get([], http_opts)
      |> decode_http_announce_response(url, family, source, http_opts)
    rescue
      e in CaseClauseError ->
        if badarg_clause?(e) do
          badarg_error(url, family, source)
        else
          reraise e, __STACKTRACE__
        end
    catch
      :exit, reason ->
        classify_http_error(reason, url, family, source)

      :error, :badarg ->
        badarg_error(url, family, source)
    end
  end

  # A bare `:badarg` out of the HTTP client is not a diagnosis, it is the
  # absence of one: it has reached us through three different doors (a raised
  # `:error, :badarg`, an `exit(:badarg)` from a connect process, and Hackney's
  # `{:error, %HTTPoison.Error{reason: :badarg}}`), and the original fix below
  # only covered the first. Route every door through here so each one yields a
  # classified reason that says what we believe happened.
  @spec classify_http_error(term(), binary(), :inet | :inet6, :inet.ip_address() | nil) ::
          Error.t()
  defp classify_http_error(:badarg, url, family, source),
    do: badarg_error(url, family, source)

  defp classify_http_error(reason, _url, _family, _source), do: %Error{reason: reason}

  # Where a bare `:badarg` comes from, in the order we can tell them apart:
  #
  # 1. The host has no address records at all (the defunct
  #    `tracker.openbittorrent.com` of 2026-09). The UDP side resolves up front
  #    (`resolve_hosts/1`) and answers `retry_in: "never"`, which
  #    `PeerDiscovery.Announce` uses to drop a dead tracker from the rotation
  #    for the session. The HTTP side hands the URL straight to Hackney, so the
  #    dead name used to come back as a `:badarg` with no `retry_in` and was
  #    re-announced every cycle forever. "Dead" needs *two* resolvers to agree:
  #    ours (`:inet.getaddrs`, via `resolve_hosts/1`) and Hackney's own
  #    (`:inet_res`, see `hackney_happy.erl`). They are separate code paths over
  #    separate caches, and against a flaky authoritative server (SERVFAIL on
  #    AAAA, intermittent on A) they disagree: ours said "nxdomain" for a host
  #    Hackney then connected to. Writing a live tracker off for the whole
  #    session on one resolver's bad moment is far worse than one more retry.
  #
  # 2. We bound a BEP 7 source address and the family of that address differs
  #    from the family of the address Hackney actually dialled. `gen_tcp:connect`
  #    does not return `{:error, :einval}` for that mismatch, it fails with
  #    `badarg` - e.g. an IPv6 source `{:ip, v6}` on a connect to an IPv4
  #    tracker address. We bind per *family* but only know which families the
  #    tracker serves if our own lookup succeeded; when it did not
  #    (`unresolved_tracker_endpoints/1`) we announce on both and let the
  #    mismatched one fail. That is harmless - the other family's announce
  #    carries the result - but it must not be reported as a bare `:badarg`
  #    that masks the real answer (see `merge_http_announces/1`).
  #
  # 3. Anything else: report the family so the log line carries evidence.
  @spec badarg_error(binary(), :inet | :inet6, :inet.ip_address() | nil) :: Error.t()
  defp badarg_error(url, family, source) do
    with host when is_binary(host) <- URI.parse(url).host,
         {:error, _} <- resolve_hosts(host),
         true <- client_resolver_finds_nothing?(host) do
      %Error{reason: {:nxdomain, host}, retry_in: "never"}
    else
      _ -> unresolved_badarg_error(family, source)
    end
  end

  @spec unresolved_badarg_error(:inet | :inet6, :inet.ip_address() | nil) :: Error.t()
  defp unresolved_badarg_error(family, nil), do: %Error{reason: {:connect_badarg, family}}

  defp unresolved_badarg_error(family, _source),
    do: %Error{reason: {:bind_family_mismatch, family}}

  # Ask the resolver Hackney itself uses (`inet_res`, A and AAAA). Only when it
  # also finds nothing is the name really dead.
  @spec client_resolver_finds_nothing?(binary()) :: boolean()
  defp client_resolver_finds_nothing?(host) do
    name = String.to_charlist(host)

    Enum.all?([:a, :aaaa], fn type ->
      match?({:error, _}, :inet_res.getbyname(name, type))
    end)
  catch
    _, _ -> false
  end

  @spec announce_http_opts(:inet | :inet6, :inet.ip_address() | nil, request_opts()) :: keyword()
  defp announce_http_opts(family, ip, opts) do
    timeout_ms = Keyword.get(opts, :http_timeout_ms, @timeout)

    [
      timeout: timeout_ms,
      recv_timeout: timeout_ms,
      hackney: http_hackney_opts(family, ip)
    ]
  end

  @spec decode_http_announce_response(
          {:ok, HTTPoison.Response.t()} | {:error, HTTPoison.Error.t()} | term(),
          binary(),
          :inet | :inet6,
          :inet.ip_address() | nil,
          keyword()
        ) :: Response.t() | Error.t()
  defp decode_http_announce_response(
         {:ok, %HTTPoison.Response{status_code: code, body: body, headers: headers}},
         url,
         family,
         ip,
         http_opts
       )
       when code in 200..299 do
    case decode_tracker_body(body, url, family, ip, headers, http_opts, 0) do
      %Response{peers: peers} = response ->
        v6 = Enum.count(peers, &ipv6_peer?/1)

        Logger.debug(
          "[tracker_announce] http family=#{family} source=#{format_source(ip)} peers=#{length(peers)} ipv6_peers=#{v6}"
        )

        response

      %Error{} = error ->
        error
    end
  end

  defp decode_http_announce_response(
         {:ok, %HTTPoison.Response{status_code: code, body: body}},
         _url,
         _family,
         _ip,
         _http_opts
       ) do
    decode_http_error_response(body, code)
  end

  defp decode_http_announce_response(
         {:error, %HTTPoison.Error{reason: reason}},
         url,
         family,
         ip,
         _http_opts
       ) do
    classify_http_error(reason, url, family, ip)
  end

  defp decode_http_announce_response(other, _, _, _, _) do
    %Error{reason: other}
  end

  # BEP 7 requires the tracker connection's source to be the address being
  # announced. The family option must accompany an IPv6 bind tuple; without it
  # Hackney's TCP connect path treats the tuple as an IPv4 bind and raises badarg.
  #
  # `nil` means "do not bind a source at all, let the routing table choose".
  # The caller decides that: `Acceptor.announce_source_ip/3` binds our announced
  # address only when the route to *this* tracker leaves through an interface
  # that owns it, swaps in the routed address when it does not (VPN, second NIC,
  # tethering) and binds nothing for a loopback tracker — 127.0.0.1/::1 is
  # reachable only over the loopback interface, which owns no global address.
  # Windows enforces that (strong host model) and fails the connect with
  # `:eaddrnotavail`; macOS/BSD are weak-host and let it through, which is why
  # the same code looked healthy there. BEP 7 is not weakened: whenever a global
  # address is valid on the route, that address is what gets bound and seen.
  #
  # `pool: false` isolates each announce. Hackney 4's named pool can terminate
  # when a request owner exits while its connection process is starting; one
  # torrent's normal shutdown must not break HTTP discovery for every torrent.
  @spec http_hackney_opts(:inet | :inet6, :inet.ip_address() | nil) :: keyword()
  defp http_hackney_opts(:inet, nil),
    do: [pool: false, connect_options: [:inet]]

  defp http_hackney_opts(:inet6, nil),
    do: [pool: false, connect_options: [:inet6]]

  defp http_hackney_opts(:inet, ip),
    do: [pool: false, connect_options: [{:ip, ip}]]

  defp http_hackney_opts(:inet6, ip),
    do: [pool: false, connect_options: [:inet6, {:ip, ip}]]

  @doc false
  @spec http_hackney_opts_for_test(:inet | :inet6, :inet.ip_address() | nil) :: keyword()
  def http_hackney_opts_for_test(family, ip), do: http_hackney_opts(family, ip)

  @doc false
  @spec badarg_error_for_test(binary(), :inet | :inet6, :inet.ip_address() | nil) :: Error.t()
  def badarg_error_for_test(url, family \\ :inet, source \\ nil),
    do: badarg_error(url, family, source)

  # Test seam: one HTTP announce attempt with an explicit family and BEP 7 source
  # bind, bypassing the model/route plumbing of `request!/4`.
  @doc false
  @spec http_announce_for_test(
          binary(),
          :inet | :inet6,
          :inet.ip_address() | nil,
          request_opts()
        ) :: Response.t() | Error.t()
  def http_announce_for_test(url, family, source, opts \\ []),
    do: http_announce_bound(url, family, source, opts)

  @doc false
  @spec loopback_tracker_for_test(binary()) :: boolean()
  def loopback_tracker_for_test(announce) do
    {_families, {_dests, _port, loopback?}} = http_tracker_endpoints(announce)
    loopback?
  end

  @doc false
  @spec tracker_dest_ctx_for_test(binary()) :: dest_ctx()
  def tracker_dest_ctx_for_test(announce), do: elem(http_tracker_endpoints(announce), 1)

  @spec format_source(:inet.ip_address() | nil) :: String.t()
  defp format_source(nil), do: "auto"
  defp format_source(ip), do: Acceptor.format_ip(ip)

  @spec badarg_clause?(term()) :: boolean()
  defp badarg_clause?(%CaseClauseError{term: :badarg}), do: true
  defp badarg_clause?(_), do: false

  @spec decode_tracker_body(
          binary(),
          binary(),
          :inet | :inet6,
          :inet.ip_address() | nil,
          list(),
          keyword(),
          0 | 1
        ) :: Response.t() | Error.t()
  defp decode_tracker_body(body, url, family, ip, headers, opts, depth) do
    body
    |> maybe_gunzip()
    |> Bento.decode!()
    |> decode_http_response()
  rescue
    _e in [Bento.SyntaxError] ->
      content_type = header_value(headers, "content-type")

      ip_str = format_source(ip)

      preview = binary_part(body, 0, min(byte_size(body), 500))

      Logger.debug(
        "HTTP tracker returned non-bencode body url=#{url} family=#{family} source=#{ip_str} content_type=#{inspect(content_type)} bytes=#{byte_size(body)} preview=#{inspect(preview)}"
      )

      # Some tracker endpoints return HTML and JS redirects.
      # Follow one redirect hop before giving up.
      case {depth, extract_js_redirect(body)} do
        {0, {:ok, redirect}} ->
          next_url = absolute_redirect(url, redirect)
          Logger.debug("HTTP tracker redirect follow url=#{next_url}")

          case HTTPoison.get(next_url, [], opts) do
            {:ok, %HTTPoison.Response{status_code: code, body: body2, headers: headers2}}
            when code in 200..299 ->
              decode_tracker_body(body2, next_url, family, ip, headers2, opts, 1)

            {:ok, %HTTPoison.Response{status_code: code, body: body2}} ->
              decode_http_error_response(body2, code)

            {:error, %HTTPoison.Error{reason: reason}} ->
              %Error{reason: reason}
          end

        _ ->
          %Error{reason: :non_bencoded_response, retry_in: "never"}
      end
  end

  # Some HTTP front ends gzip a body we never asked to be compressed (we send no
  # `Accept-Encoding`, so RFC 9110 says they must not, but a CDN/WAF in front of
  # an old tracker does it anyway), and Hackney only decompresses on request.
  # A gzip stream starts with the magic bytes 0x1F 0x8B, which can never begin
  # a bencoded value (those start with `d`, `l`, `i` or a digit), so the magic
  # alone is an unambiguous signal and no header parsing is needed.
  #
  # The tracker is not trusted and DEFLATE expands up to about 1000:1, so the
  # output is inflated in chunks and capped: a few KB on the wire must not turn
  # into gigabytes of heap. A real announce or scrape reply is a few KB. A body
  # over the cap, or a corrupt one, is left as it came and fails to decode.
  @max_gunzipped_bytes 4 * 1024 * 1024
  @gzip_window_bits 31

  @spec maybe_gunzip(binary()) :: binary()
  defp maybe_gunzip(<<0x1F, 0x8B, _rest::binary>> = body) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, @gzip_window_bits)

      case inflate_capped(z, :zlib.safeInflate(z, body), [], 0) do
        {:ok, plain} ->
          # Raises on a truncated stream.
          :ok = :zlib.inflateEnd(z)
          plain

        :too_large ->
          body
      end
    catch
      _kind, _reason -> body
    after
      :zlib.close(z)
    end
  end

  defp maybe_gunzip(body), do: body

  @spec inflate_capped(:zlib.zstream(), {:continue | :finished, iodata()}, iodata(), integer()) ::
          {:ok, binary()} | :too_large
  defp inflate_capped(z, {status, chunk}, acc, size) do
    size = size + IO.iodata_length(chunk)

    cond do
      size > @max_gunzipped_bytes -> :too_large
      status == :finished -> {:ok, IO.iodata_to_binary([acc, chunk])}
      true -> inflate_capped(z, :zlib.safeInflate(z, []), [acc, chunk], size)
    end
  end

  @spec header_value(list(), binary()) :: binary() | nil
  defp header_value(headers, key) do
    down = String.downcase(key)

    Enum.find_value(headers, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == down, do: v

      {k, v} when is_list(k) and is_list(v) ->
        if String.downcase(List.to_string(k)) == down, do: List.to_string(v)

      _ ->
        nil
    end)
  end

  @spec extract_js_redirect(binary()) :: {:ok, binary()} | :error
  defp extract_js_redirect(body) do
    case Regex.run(~r/window\.location\.href\s*=\s*"([^"]+)"/, body, capture: :all_but_first) do
      [path] when is_binary(path) and byte_size(path) > 0 -> {:ok, path}
      _ -> :error
    end
  end

  @spec absolute_redirect(binary(), binary()) :: binary()
  defp absolute_redirect(base_url, redirect) do
    base_url
    |> URI.parse()
    |> URI.merge(redirect)
    |> URI.to_string()
  end

  @doc false
  @spec extract_js_redirect_for_test(binary()) :: {:ok, binary()} | :error
  def extract_js_redirect_for_test(body), do: extract_js_redirect(body)

  @doc false
  @spec absolute_redirect_for_test(binary(), binary()) :: binary()
  def absolute_redirect_for_test(base_url, redirect), do: absolute_redirect(base_url, redirect)

  @doc false
  @spec decode_http_response_for_test(map()) :: Response.t() | Error.t()
  def decode_http_response_for_test(map) when is_map(map), do: decode_http_response(map)

  @doc false
  @spec merge_http_announces_for_test([Response.t() | Error.t()]) :: Response.t() | Error.t()
  def merge_http_announces_for_test(list) when is_list(list), do: merge_http_announces(list)

  @doc false
  @spec decode_http_scrape_body_for_test(binary(), Torrent.hash()) ::
          scrape_result() | Error.t()
  def decode_http_scrape_body_for_test(body, hash),
    do: decode_http_scrape_body(body, hash)

  @spec decode_http_response(map()) :: Response.t() | Error.t()
  defp decode_http_response(%{"failure reason" => reason} = map) do
    %Error{
      reason: reason,
      # Tracker.Error.retry_in is an internal seconds value. BEP 31's wire
      # value is minutes, so normalize it at the HTTP decode boundary; UDP and
      # connection-id errors already populate this field in seconds.
      retry_in: bep31_retry_interval_seconds(Map.get(map, "retry in"))
    }
  end

  defp decode_http_response(map) when is_map(map) do
    peers_v4 = Map.get(map, "peers", []) |> to_peers_v4()
    peers_v6 = Map.get(map, "peers6", []) |> to_peers_v6()

    %Response{
      # Tracker data is untrusted: a non-integer or negative interval would crash
      # (or hammer, as a negative timer) the scheduler downstream, so anything
      # that is not a non-negative integer falls back to the BEP 3 default.
      interval: non_neg_int_or(Map.get(map, "interval"), default_interval()),
      min_interval: non_neg_int_or(Map.get(map, "min interval"), nil),
      complete: non_neg_int_or(Map.get(map, "complete"), 0),
      incomplete: non_neg_int_or(Map.get(map, "incomplete"), 0),
      external_ip: valid_external_ip(Map.get(map, "external ip")),
      peers: peers_v4 ++ peers_v6
    }
  end

  # BEP 3: the response is a bencoded *dictionary*. A bare integer, list or
  # string is bencode but not a tracker reply (typically some unrelated service
  # answering on that port); say what we got instead of crashing the request
  # task, which would lose the failure entirely (no log, no retry backoff).
  defp decode_http_response(other) do
    %Error{reason: {:bad_response, "bencode top level is #{bencode_kind(other)}, not a dict"}}
  end

  @spec bencode_kind(term()) :: String.t()
  defp bencode_kind(term) when is_integer(term), do: "an integer"
  defp bencode_kind(term) when is_list(term), do: "a list"
  defp bencode_kind(term) when is_binary(term), do: "a string"
  defp bencode_kind(_term), do: "an unknown term"

  @spec non_neg_int_or(term(), default) :: non_neg_integer() | default when default: term()
  defp non_neg_int_or(value, _default) when is_integer(value) and value >= 0, do: value
  defp non_neg_int_or(_value, default), do: default

  @spec decode_http_error_response(binary(), non_neg_integer()) :: Error.t()
  defp decode_http_error_response(body, status_code) do
    result =
      body
      |> Bento.decode!()
      |> decode_http_response()

    case result do
      # A non-2xx status with a body that is not a tracker dictionary: the status
      # is the better evidence than "bad bencode".
      %Error{reason: {:bad_response, _}} -> %Error{reason: {:http_status, status_code}}
      %Error{} = error -> error
      _response -> %Error{reason: {:http_status, status_code}}
    end
  rescue
    _ -> %Error{reason: {:http_status, status_code}}
  end

  @spec bep31_retry_interval_seconds(term()) :: non_neg_integer() | binary() | nil
  defp bep31_retry_interval_seconds(value) when value in ["never", :never], do: "never"

  defp bep31_retry_interval_seconds(minutes) when is_integer(minutes) and minutes >= 0,
    do: minutes * 60

  defp bep31_retry_interval_seconds(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {minutes, ""} when minutes >= 0 -> minutes * 60
      _ -> nil
    end
  end

  defp bep31_retry_interval_seconds(_), do: nil

  defp valid_external_ip(ip) when is_binary(ip) and byte_size(ip) in [4, 16], do: ip
  defp valid_external_ip(_ip), do: nil

  @spec merge_http_announces(list(Response.t() | Error.t())) :: Response.t() | Error.t()
  defp merge_http_announces(list) do
    {oks, errs} = Enum.split_with(list, &match?(%Response{}, &1))

    case oks do
      [%Response{} | _] ->
        Enum.reduce(oks, nil, fn resp, acc -> merge_resp(acc, resp) end)

      [] ->
        # If both failed, return the "best" error. A `:bind_family_mismatch` is
        # only the artefact of probing a family the tracker does not serve (see
        # `badarg_error/3`); the other family's error is the tracker's real
        # answer, so never let the artefact mask it.
        Enum.find(errs, &(not family_mismatch?(&1))) || List.first(errs) ||
          %Error{reason: :unknown}
    end
  end

  @spec family_mismatch?(Error.t()) :: boolean()
  defp family_mismatch?(%Error{reason: {:bind_family_mismatch, _family}}), do: true
  defp family_mismatch?(_error), do: false

  @spec merge_resp(Response.t() | nil, Response.t()) :: Response.t()
  defp merge_resp(nil, %Response{} = b), do: b

  defp merge_resp(%Response{} = a, %Response{} = b) do
    peers =
      (a.peers ++ b.peers)
      |> Enum.uniq_by(&{&1.ip, &1.port})

    %Response{
      interval: min(a.interval, b.interval),
      min_interval: merge_min_interval(a.min_interval, b.min_interval),
      complete: max(a.complete, b.complete),
      incomplete: max(a.incomplete, b.incomplete),
      external_ip: a.external_ip || b.external_ip,
      peers: peers
    }
  end

  @spec merge_min_interval(non_neg_integer() | nil, non_neg_integer() | nil) ::
          non_neg_integer() | nil
  defp merge_min_interval(nil, nil), do: nil
  defp merge_min_interval(nil, value), do: value
  defp merge_min_interval(value, nil), do: value
  defp merge_min_interval(left, right), do: max(left, right)

  @doc """
  BEP 15 § Connect — obtain a connection_id with exponential backoff retransmission.

  Sends action=0 with magic `protocol_id`, validates action/transaction_id on response,
  and returns `%Tracker.Error{}` (including `reason: :timeout`) instead of raising.
  """
  @spec udp_connect(port(), :inet.ip_address(), :inet.port_number(), request_opts()) ::
          connection_id() | Error.t()
  def udp_connect(socket, ip, port, opts \\ []) do
    transaction_id = generate_transaction_id()
    packet = UDP.encode_connect(transaction_id)
    max_attempts = Keyword.get(opts, :max_udp_attempts, UDP.max_backoff_attempt())

    do_udp_request(socket, ip, port, packet, transaction_id,
      expected: :connect,
      attempt: 0,
      max_udp_attempts: max_attempts
    )
  end

  @doc """
  BEP 15 § Scrape — query seeders/completed/leechers for up to 74 info_hashes per request.

  Multiple hashes are chunked automatically. Returns a map of hash => stats or `%Tracker.Error{}`.
  """
  @spec udp_scrape(port(), :inet.ip_address(), :inet.port_number(), [Torrent.hash()], keyword()) ::
          %{Torrent.hash() => scrape_stats()} | Error.t()
  def udp_scrape(socket, ip, port, hashes, opts \\ [])

  def udp_scrape(_socket, _ip, _port, [], _opts), do: %{}

  def udp_scrape(socket, ip, port, hashes, opts) do
    with_connection_id(
      socket,
      ip,
      port,
      fn connection_id ->
        scrape_hash_chunks(socket, ip, port, connection_id, hashes, opts)
      end,
      opts
    )
  end

  @spec do_udp_scrape(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          connection_id(),
          [Torrent.hash()],
          keyword()
        ) :: {:ok, %{Torrent.hash() => scrape_stats()}} | Error.t()
  defp do_udp_scrape(socket, ip, port, connection_id, hashes, opts) do
    transaction_id = generate_transaction_id()
    packet = UDP.encode_scrape(connection_id, transaction_id, hashes)
    max_attempts = Keyword.get(opts, :max_udp_attempts, UDP.max_backoff_attempt())

    case do_udp_request(socket, ip, port, packet, transaction_id,
           expected: :scrape,
           hash_count: length(hashes),
           attempt: 0,
           max_udp_attempts: max_attempts
         ) do
      stats_list when is_list(stats_list) ->
        {:ok, Map.new(Enum.zip(hashes, stats_list))}

      %Error{} = error ->
        error
    end
  end

  @spec udp_announce(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          connection_id(),
          Torrent.hash(),
          stats(),
          :inet | :inet6,
          request_opts()
        ) :: Response.t() | Error.t()
  defp udp_announce(socket, ip, port, connection_id, hash, stats, family, opts) do
    case resolve_stats(hash, stats) do
      :skip ->
        model_not_ready_error()

      {:ok, announce_stats} ->
        do_udp_announce(socket, ip, port, connection_id, hash, announce_stats, family, opts)
    end
  end

  defp do_udp_announce(socket, ip, port, connection_id, hash, announce_stats, family, opts) do
    transaction_id = generate_transaction_id()

    packet =
      encode_udp_announce(connection_id, transaction_id, hash, announce_stats, family, opts)

    max_attempts = Keyword.get(opts, :max_udp_attempts, UDP.max_backoff_attempt())

    request_opts =
      [
        expected: :announce,
        family: family,
        attempt: 0,
        max_udp_attempts: max_attempts
      ]
      |> maybe_put_announce_retry_packet(%{
        socket: socket,
        ip: ip,
        port: port,
        transaction_id: transaction_id,
        hash: hash,
        announce_stats: announce_stats,
        family: family,
        opts: opts
      })

    case do_udp_request(socket, ip, port, packet, transaction_id, request_opts) do
      %Response{peers: peers} = response ->
        v6 = Enum.count(peers, &ipv6_peer?/1)

        Logger.debug(
          "[tracker_announce] udp family=#{family} tracker=#{Acceptor.format_ip(ip)}:#{port} peers=#{length(peers)} ipv6_peers=#{v6}"
        )

        response

      %Error{} = error ->
        error

      {:error, reason} ->
        %Error{reason: reason}

      other ->
        %Error{reason: other}
    end
  end

  # Only the full announce ladder can outlive BEP 15's one-minute connection-id
  # validity window. Before each of its retries, ask the cache again: it returns
  # the same id while valid and performs a fresh connect after expiry.
  defp maybe_put_announce_retry_packet(request_opts, ctx) do
    if Keyword.fetch!(request_opts, :max_udp_attempts) == UDP.max_backoff_attempt() do
      retry_packet = fn -> build_announce_retry_packet(ctx) end
      Keyword.put(request_opts, :retry_packet, retry_packet)
    else
      request_opts
    end
  end

  @spec build_announce_retry_packet(map()) :: {:ok, iodata()} | Error.t()
  defp build_announce_retry_packet(%{
         socket: socket,
         ip: ip,
         port: port,
         transaction_id: transaction_id,
         hash: hash,
         announce_stats: announce_stats,
         family: family,
         opts: opts
       }) do
    case fetch_connection_id(socket, ip, port, opts) do
      {:ok, id} ->
        {:ok, encode_udp_announce(id, transaction_id, hash, announce_stats, family, opts)}

      %Error{} = error ->
        error
    end
  end

  @spec do_udp_request(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          iodata(),
          <<_::32>>,
          keyword()
        ) :: connection_id() | Response.t() | [scrape_stats()] | Error.t()
  defp do_udp_request(socket, ip, port, packet, transaction_id, opts) do
    attempt = Keyword.fetch!(opts, :attempt)
    max_attempts = Keyword.get(opts, :max_udp_attempts, UDP.max_backoff_attempt())

    if attempt > max_attempts do
      %Error{reason: :timeout}
    else
      # The socket can be closed by a racing announce for the same tracker.
      case :gen_udp.send(socket, ip, port, packet) do
        :ok ->
          do_udp_request_recv(
            socket,
            ip,
            port,
            packet,
            transaction_id,
            opts,
            attempt,
            max_attempts
          )

        {:error, reason} ->
          %Error{reason: reason}
      end
    end
  end

  defp do_udp_request_recv(socket, ip, port, packet, transaction_id, opts, attempt, max_attempts) do
    timeout_ms = udp_backoff_ms(attempt)

    case udp_recv_until(socket, ip, port, transaction_id, timeout_ms, opts) do
      {:ok, result} ->
        result

      {:error, :timeout} ->
        retry_udp_request(socket, ip, port, packet, transaction_id, opts, attempt, max_attempts)

      {:error, reason} when is_binary(reason) ->
        %Error{reason: reason}

      {:error, reason} ->
        %Error{reason: reason}
    end
  end

  defp retry_udp_request(
         socket,
         ip,
         port,
         packet,
         transaction_id,
         opts,
         attempt,
         max_attempts
       ) do
    next_attempt = attempt + 1
    next_opts = Keyword.merge(opts, attempt: next_attempt, max_udp_attempts: max_attempts)

    if next_attempt > max_attempts do
      %Error{reason: :timeout}
    else
      retry_with_next_packet(socket, ip, port, packet, transaction_id, opts, next_opts)
    end
  end

  @spec retry_with_next_packet(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          iodata(),
          <<_::32>>,
          keyword(),
          keyword()
        ) :: connection_id() | Response.t() | [scrape_stats()] | Error.t()
  defp retry_with_next_packet(socket, ip, port, packet, transaction_id, opts, next_opts) do
    case Keyword.get(opts, :retry_packet) do
      retry_packet when is_function(retry_packet, 0) ->
        case retry_packet.() do
          {:ok, refreshed_packet} ->
            do_udp_request(socket, ip, port, refreshed_packet, transaction_id, next_opts)

          %Error{} = error ->
            error
        end

      nil ->
        do_udp_request(socket, ip, port, packet, transaction_id, next_opts)
    end
  end

  @spec udp_recv_until(
          port(),
          :inet.ip_address(),
          :inet.port_number(),
          <<_::32>>,
          non_neg_integer(),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  defp udp_recv_until(socket, ip, port, transaction_id, timeout_ms, opts) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    recv_loop(socket, ip, port, transaction_id, deadline_ms, opts)
  end

  defp recv_loop(socket, ip, port, transaction_id, deadline_ms, opts) do
    remaining_ms = deadline_ms - System.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      {:error, :timeout}
    else
      do_recv_loop(remaining_ms, deadline_ms, socket, ip, port, transaction_id, opts)
    end
  end

  defp do_recv_loop(remaining_ms, deadline_ms, socket, ip, port, transaction_id, opts) do
    case :gen_udp.recv(socket, 0, remaining_ms) do
      {:ok, {from_ip, from_port, body}} ->
        # BEP 15: responses are matched by transaction id, not source address —
        # multihomed trackers may answer from another IP. Undecodable datagrams
        # only fail the request when they come from the tracker itself; stray
        # traffic (scanners, stale peers) is dropped and the wait continues.
        case UDP.classify_response(body, transaction_id, opts) do
          :ignore ->
            recv_loop(socket, ip, port, transaction_id, deadline_ms, opts)

          {:ok, result} ->
            {:ok, result}

          {:error, _reason} when from_ip != ip or from_port != port ->
            recv_loop(socket, ip, port, transaction_id, deadline_ms, opts)

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec encode_udp_announce(
          connection_id(),
          <<_::32>>,
          Torrent.hash(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), 0..3},
          :inet | :inet6,
          request_opts()
        ) :: iodata()
  defp encode_udp_announce(
         connection_id,
         transaction_id,
         hash,
         {uploaded, downloaded, left, event},
         family,
         opts
       ) do
    ip_field = udp_announce_ip_field(family, Keyword.get(opts, :source_role, :primary))

    UDP.encode_announce(connection_id, transaction_id, hash, Peer.id(),
      uploaded: uploaded,
      downloaded: downloaded,
      left: left,
      event: event,
      ip_field: ip_field,
      key: Acceptor.key(),
      num_want: numwant(left, event),
      port: Acceptor.port()
    )
  end

  # BEP 15 § Announce — IPv6 clients set ip_field to 0; tracker learns address from packet source.
  # An added BEP 7 source does the same on IPv4: the primary address in the
  # field would make the tracker record the primary for this announce too.
  @spec udp_announce_ip_field(:inet | :inet6, Fanout.role()) :: <<_::32>>
  defp udp_announce_ip_field(:inet6, _role), do: <<0::32>>
  defp udp_announce_ip_field(:inet, :secondary), do: <<0::32>>

  defp udp_announce_ip_field(:inet, :primary) do
    case Acceptor.ipv4_binary() do
      <<a, b, c, d>> -> <<a, b, c, d>>
      _ -> <<0::32>>
    end
  end

  @doc false
  @spec encode_udp_announce_for_test(
          connection_id(),
          <<_::32>>,
          Torrent.hash(),
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), 0..3},
          :inet | :inet6,
          request_opts()
        ) :: iodata()
  def encode_udp_announce_for_test(connection_id, transaction_id, hash, stats, family, opts \\ []) do
    encode_udp_announce(connection_id, transaction_id, hash, stats, family, opts)
  end

  # HTTP trackers typically return:
  # - "peers": compact IPv4 peers (6-byte entries) when compact=1 (BEP 23)
  # - "peers6": compact IPv6 peers (18-byte entries) (BEP 7, widely deployed)
  @spec to_peers_v4(binary() | list() | any()) :: list(Peer.t())
  defp to_peers_v4(bin) when is_binary(bin), do: UDP.parse_compact_peers(bin, :inet)
  defp to_peers_v4(list) when is_list(list), do: parse_peer_dicts(list)
  defp to_peers_v4(_), do: []

  @spec to_peers_v6(binary() | list() | any()) :: list(Peer.t())
  defp to_peers_v6(bin) when is_binary(bin), do: UDP.parse_compact_peers(bin, :inet6)
  defp to_peers_v6(list) when is_list(list), do: parse_peer_dicts(list)
  defp to_peers_v6(_), do: []

  @spec parse_peer_dicts(list(map())) :: list(Peer.t())
  defp parse_peer_dicts(list), do: Enum.flat_map(list, &parse_peer_dict/1)

  # BEP 3 dictionary model. The port comes from an untrusted tracker, so it must
  # be a real TCP port (1..65535) before it can reach the dialer; a string or
  # out-of-range port drops that one entry rather than the whole response.
  @spec parse_peer_dict(term()) :: [Peer.t()]
  defp parse_peer_dict(%{"port" => port, "ip" => ip} = entry) when port in 1..65_535 do
    case parse_ip(ip) do
      {:ok, ip_tuple} -> [%Peer{id: Map.get(entry, "peer id"), port: port, ip: ip_tuple}]
      :error -> []
    end
  end

  defp parse_peer_dict(_entry), do: []

  @spec parse_ip(binary() | :inet.ip_address()) :: {:ok, :inet.ip_address()} | :error
  defp parse_ip(ip) when is_tuple(ip), do: {:ok, ip}

  defp parse_ip(ip) when is_binary(ip) do
    # Dictionary-model hostnames are deliberately not resolved here. Tracker
    # responses are untrusted and resolving an unbounded list would put
    # synchronous DNS work on the announce decode path.
    parsed =
      ip
      |> String.to_charlist()
      |> :inet.parse_address()

    case parsed do
      {:ok, addr} -> {:ok, addr}
      {:error, _} -> :error
    end
  end

  @doc false
  @spec resolve_hosts(binary()) ::
          {:ok, [{:inet.ip_address(), :inet | :inet6}]} | {:error, term()}
  def resolve_hosts(host) do
    char_host = String.to_charlist(host)

    v4 =
      case :inet.getaddrs(char_host, :inet) do
        {:ok, ips} -> Enum.map(ips, &{&1, :inet})
        {:error, _} -> []
      end

    v6 =
      case :inet.getaddrs(char_host, :inet6) do
        {:ok, ips} -> Enum.map(ips, &{&1, :inet6})
        {:error, _} -> []
      end

    case v4 ++ v6 do
      [] ->
        {:error, :nxdomain}

      hosts ->
        {:ok, hosts}
    end
  end

  @spec resolve_stats(Torrent.hash(), :auto | keyword()) ::
          {:ok, {non_neg_integer(), non_neg_integer(), non_neg_integer(), 0..3}} | :skip
  defp resolve_stats(hash, :auto) do
    if Torrent.Model.has_hash?(hash) do
      try do
        [uploaded, downloaded, left, event] =
          Torrent.get(hash, [:uploaded, :downloaded, :left, :event])

        {:ok, {uploaded, downloaded, left, event}}
      catch
        :exit, _ -> :skip
      end
    else
      :skip
    end
  end

  defp resolve_stats(_hash, stats) when is_list(stats) do
    uploaded = Keyword.get(stats, :uploaded, 0)
    downloaded = Keyword.get(stats, :downloaded, 0)
    left = Keyword.get(stats, :left, Magnet.metadata_left())
    event = Keyword.get(stats, :event, Torrent.started())
    {:ok, {uploaded, downloaded, left, event}}
  end

  @spec generate_transaction_id() :: <<_::32>>
  defp generate_transaction_id,
    do: :crypto.strong_rand_bytes(4)

  # BEP 15 § Time outs — overridable in test via `:udp_backoff_ms` application env.
  @spec udp_backoff_ms(0..8) :: pos_integer()
  defp udp_backoff_ms(attempt) do
    case Application.get_env(:elixir_torrent, :udp_backoff_ms) do
      fun when is_function(fun, 1) -> fun.(attempt)
      _ -> UDP.backoff_timeout_seconds(attempt) * 1_000
    end
  end

  @doc false
  @spec udp_exhausted?(non_neg_integer()) :: boolean()
  def udp_exhausted?(attempt) when is_integer(attempt), do: attempt > UDP.max_backoff_attempt()

  @doc false
  @spec udp_backoff_ms_for_test(non_neg_integer()) :: pos_integer()
  def udp_backoff_ms_for_test(attempt), do: udp_backoff_ms(attempt)

  # A seed needs peers too: behind NAT it can reach a leecher only by dialling it.
  # It dials gently (see `Peer.ConnectionManager`), so the usual default is enough.
  # A `stopped` announce has no use for peers.
  @spec numwant(non_neg_integer(), 0..3) :: non_neg_integer()
  defp numwant(left, event) do
    cond do
      event == Torrent.stopped() -> 0
      left == 0 -> 50
      true -> 200
    end
  end

  @spec ipv6_peer?(Peer.t()) :: boolean()
  defp ipv6_peer?(%Peer{ip: ip}), do: tuple_size(ip) == 8
  defp ipv6_peer?(_), do: false
end
