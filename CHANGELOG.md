# Changelog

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
