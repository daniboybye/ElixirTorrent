defmodule ProtocolConstants do
  @moduledoc false

  # Constants that other modules need while they compile (guards and patterns).
  # This module depends on nothing, on purpose: reading a constant straight from
  # its owner (`Peer.LTEP`, `Torrent`, …) made a compile-time edge into the big
  # runtime cycle, so a change almost anywhere recompiled the whole cycle.

  # BEP 3 block: the largest `request` a peer is expected to serve.
  @spec block_length() :: 16_384
  def block_length, do: 16_384

  # BEP 10 extension protocol.
  @spec ltep_message_id() :: 20
  def ltep_message_id, do: 20

  @spec ltep_handshake_id() :: 0
  def ltep_handshake_id, do: 0

  @spec ltep_max_message_size() :: 1_048_576
  def ltep_max_message_size, do: 1_048_576

  # BEP 9: a metadata block plus room for its bencoded header. The header is
  # normally under 100 bytes; the small bounded allowance covers key ordering and
  # integer widths while rejecting a declared ut_metadata frame before
  # Peer.Sender buffers an attacker-sized body.
  @spec ut_metadata_max_payload_size() :: 17_408
  def ut_metadata_max_payload_size, do: 16_384 + 1_024

  @spec stopped_event() :: 3
  def stopped_event, do: 3
end
