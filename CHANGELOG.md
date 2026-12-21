# Changelog

## 0.1.13

### Fixed
- **CS101 Streaming FT 1.2 Resynchronization & Stale Buffer Recovery**:
  - Added `IEC60870.CS101.Frame.extract_stream/2` for continuous byte-by-byte resynchronization on invalid start bytes, malformed `0x68` headers, and bad checksums without swallowing overlapping or trailing valid frames.
  - Added `IEC60870.CS101.Frame.recover_stale_buffer/3` and wired stale incomplete-frame recovery into `IEC60870.CS101.Master` and `IEC60870.CS101.Slave` before `timeout_for_ack` retransmission (while preserving valid split variable frames containing embedded ACKs/`0xE5` and respecting `use_single_char_ack: false`).
  - Cleared `recv_buffer` on managed UART reopen.
- **CS101 Balanced & Unbalanced Frame Validation**:
  - Validated link address and peer `DIR` bit (`ctrl.dir == not bll.dir`) in CS101 balanced `handle_frame/5` before updating `last_received_msg` or mutating link state.
  - Ignored late/unsolicited secondary frames when `PrimaryUnbalanced` is not waiting for a response, preventing spurious `:error` link resets.
  - Ignored shared-bus `0xE5` and `PRM=0` echo frames on `SecondaryUnbalanced` without entering `:error`, and added `address_length: 0` handling.

### Added
- Added `fuzz/cs101_delay_replay.exs` for CS101 stream fragmentation, noise, delayed ACK, and masked-frame replay verification.

## 0.1.12

### Security & Reliability
- **CS104 Slave Acceptor Crash Isolation & Non-Blocking TLS Handshake**:
  - Replaced `spawn_link` with `spawn_monitor` for `IEC60870.CS104.Slave` accept loops, automatically respawning on unexpected exits and applying bounded backoff (`50ms..500ms`) on transient accept errors.
  - Handled `:gen_tcp.controlling_process/2` and `:ssl.controlling_process/2` failures cleanly by closing the socket without crashing the acceptor or server.
  - Offloaded `:ssl.handshake/2` from the accept loop into per-connection workers to prevent slow TLS clients from causing Head-of-Line blocking.
- **CS104 Socket Backpressure & Receive Buffer Bounds**:
  - Switched both `IEC60870.CS104.Slave` connection workers and `IEC60870.CS104.Connection` from `active: true` to `active: :once` with explicit `setopts` error handling.
  - Added configurable `:max_buffer_bytes` (default `65_536`), emitting `[:iec60870, :cs104, :decode_error]` with `reason: :buffer_overflow` and closing the connection on overflow.
- **CS104 Client Secure TLS Defaults**:
  - Defaulted `IEC60870.CS104.Connection` TLS options to `verify: :verify_peer`, system CA certificates (`:public_key.cacerts_get/0`), and hostname SNI when `:verify` / `:cacerts` / `:cacertfile` are omitted, while preserving explicit `verify: :verify_none` overrides.

## 0.1.11

### Fixed
- **CS101 Balanced Secondary Reply Destination Address**:
  - Use `other_station_address` (receiver's link address) instead of local `address` for `FC=11` (link status response), fixed-frame `FC=0` ACK (`use_single_char_ack: false`), and `FC=15` (service not implemented) in CS101 balanced link layer, matching IEC 60870-5-101 balanced address rules for both 1-byte and 2-byte link addresses.
  - Default `other_station_address` to `link_address` in `CS101.Slave` and `own_address` to `slave_address` in `CS101.Master` unless explicitly overridden, preventing unexpected address `0` replies in single-address balanced links.

## 0.1.10

### Added
- **CS101 Balanced Master Bidirectional Reset Gate (`require_bidirectional_reset`)**:
  - Added optional `require_bidirectional_reset: false` (default `false`) to CS101 balanced link layer, `CS101.Master`, and `CS101.Slave`.
  - When enabled on a balanced Master, the link waits in `:pll_wait_remote_reset` after receiving ACK for its own `FC=0` until the remote station's `FC=0` is also received and acknowledged before reporting `:available` (`:bidirectional_reset_confirmed`) and transmitting queued business ASDUs.
  - Reuses `ll_params.timeout_link_state` as the remote reset wait deadline, reporting `:error` with `reason: :remote_reset_timeout` (and `[:iec60870, :cs101, :timer]`) on timeout and clearing both directions on link re-initialization.

## 0.1.9

### Changed
- **Opt-In Raw Frame Telemetry (`raw_message`)**:
  - `[:iec60870, :cs104, :raw_message]` and `[:iec60870, :cs101, :raw_message]` are now disabled by default (`false`) for zero steady-state overhead, controlled at runtime via `IEC60870.Telemetry.set_raw_frame/1` and `IEC60870.Telemetry.set_raw_frame_owner/1` (auto-disables when the owner process exits). Metadata includes `direction`, `transport`, `bytes`, `redacted?: false`, `summary`, `pid`, and merged `telemetry_context`.

## 0.1.8

### Added
- **CS101 Unbalanced Multi-Slave Addressing & Auto-Polling**:
  - Added optional `slave_address \\ nil` parameter to `CS101.Master.send_interrogation_command/5`, `send_counter_interrogation_command/5`, `send_read_command/4`, `send_clock_sync_command/4`, `send_test_command/3`, and `send_link_layer_test_function/2` to eliminate concurrent `use_slave_address/2` races.
  - Added optional `auto_poll_ms` on `CS101.Master.start_link/1` for built-in backpressure-aware unbalanced polling across configured `slaves`.
- **CS101 Managed UART Lifecycle**:
  - `CS101.Master.start_link/1` and `CS101.Slave.start_link/1` now accept `tty:` and `uart_opts:` directly (preserving `transport: {mod, handle}` compatibility), handling `{:circuits_uart, ...}` data/errors internally, emitting `:io_error` telemetry and owner notifications, supporting configurable `uart_error_policy` (`:notify | :reopen | :stop`), and releasing the UART in `terminate/2`.
- **Telemetry Context Passthrough**:
  - Added optional `telemetry_context: map()` on `CS101.Master`, `CS101.Slave`, `CS104.Connection`, and `CS104.Slave` (propagated to client connection workers), merged underneath native library metadata so core keys cannot be overwritten.

## 0.1.7

### Added
- **P1 Telemetry diagnostics**:
  - Enriched `[:iec60870, :cs104, :connection_event]` with `protocol`, `role`, `stage`, `result`, `reason`, `previous_state`, `state`, `procedure` (`:startdt` / `:stopdt`), `timer`, monotonic `duration` on TCP connect, and `unacked_count` on close; preserved server `peer` and `queue_key` on close and rejection reasons on accept.
  - Enriched `[:iec60870, :cs101, :link_state]` with `protocol`, `role`, `previous_state`, `reason`, and `retry_count` across Master and Slave (balanced and unbalanced).
  - Added `[:iec60870, :cs101, :transport]` for UART open/close (`duration`, underlying error reason), transport attach, and send I/O errors.
- **P2 Telemetry diagnostics**:
  - Added `[:iec60870, :cs104, :frame_send]` and `[:iec60870, :cs101, :frame_send]` recording transport send results (`result`, `reason`, `frame_type`, `byte_count`, `duration`).
  - Added `[:iec60870, :cs104, :decode_error]` and `[:iec60870, :cs101, :decode_error]` separating `:frame_decode` and `:asdu_decode` failures without raw payload leakage.
  - Added `[:iec60870, :cs104, :window]` (`:window_full`, `:window_recovered`, `:window_rejected`), `[:iec60870, :cs104 | :cs101, :timer]`, and `[:iec60870, :cs104 | :cs101, :queue]` (`:overflow_drop`, `:queue_full`).

## 0.1.6

### Added
- Protocol decoder fuzzing harness (`fuzz/fuzz_decoders.exs`) covering CS101 FT 1.2, CS104 APCI, ASDU, CPTime, and BCR decoders.
- End-to-end substation demonstration (`demos/substation_demo.exs`) and new examples for CS101 master-first bidirectional reset (`examples/cs101_bidirectional_reset/`) and CS104 multi-group ASDU routing (`examples/cs104_multi_group_routing/`).
- `SECURITY.md` and GitHub Actions CI workflow (`.github/workflows/ci.yml`).

### Fixed
- Reset `next_fcb: true` on both `FC=0` (`Reset Remote Link`) transmit paths in CS101 balanced link layer (`LinkLayer.Balanced`).

### Changed
- Updated dependencies (`telemetry` to `1.4.3`, `ex_doc` to `~> 0.40` / `0.40.5`, optional `circuits_uart` hint to `~> 1.7`).

## 0.1.5

### Added
- Support `initiate_link: :after_remote_reset` for master-first bidirectional link reset in CS101 balanced mode.
- Runtime `set_initiate_link/2` API on `IEC60870.CS101.Master`, `IEC60870.CS101.Slave`, and CS101 balanced link layer (`LinkLayer.Balanced`).

## 0.1.3

### Added
- `IEC60870.CS104.Slave.enqueue_asdu_to_group/3` for per-redundancy-group ASDU enqueueing in `:multiple_redundancy_groups` mode.
- Configurable `:initiate_link` and `:auto_link_test` options in CS101 balanced mode.

## 0.1.0

### Added
- Initial pure-Elixir release of IEC 60870-5-101 and IEC 60870-5-104 protocol stack.
