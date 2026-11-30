#!/usr/bin/env elixir
# examples/cs104_multi_group_routing/multi_group_example.exs
# Demonstrates per-redundancy-group ASDU routing via `Slave.enqueue_asdu_to_group/3`
# on a single CS104 Slave port.
# Run with: mix run examples/cs104_multi_group_routing/multi_group_example.exs

alias IEC60870.ASDU
alias IEC60870.CS104.{Connection, RedundancyGroup, Slave}
alias IEC60870.IO.Monitoring

IO.puts("=================================================================")
IO.puts(" IEC 60870-5-104 Multi-Group Targeted ASDU Routing Example")
IO.puts("=================================================================")

rg_a = RedundancyGroup.new("StationA", ["127.0.0.1"])
rg_b = RedundancyGroup.new("StationB", ["127.0.0.2"])

{:ok, slave} =
  Slave.start_link(
    port: 0,
    server_mode: :multiple_redundancy_groups,
    redundancy_groups: [rg_a, rg_b]
  )

{:ok, port} = Slave.get_port(slave)
IO.puts("[Slave] Listening on 127.0.0.1:#{port} with groups StationA & StationB")

{:ok, client_a} =
  Connection.start_link(
    host: "127.0.0.1",
    port: port,
    asdu_handler: fn _conn, asdu ->
      IO.puts("[Client A (StationA)] Received ASDU: Type=#{asdu.type_id}, CA=#{asdu.ca}")
    end
  )

:ok = Connection.connect(client_a)
:ok = Connection.send_start_dt(client_a)
Process.sleep(200)

asdu_a =
  ASDU.new(:m_sp_na_1,
    cot: :spontaneous,
    ca: 101,
    objects: [Monitoring.single_point(1, true, 0x00)]
  )

asdu_b =
  ASDU.new(:m_me_nc_1,
    cot: :spontaneous,
    ca: 202,
    objects: [Monitoring.measured_value_short(2, 220.5, 0x00)]
  )

:ok = Slave.enqueue_asdu_to_group(slave, "StationA", asdu_a)
:ok = Slave.enqueue_asdu_to_group(slave, rg_b, asdu_b)

Process.sleep(200)

IO.puts(
  "[Slave] Remaining queued entries for StationB (offline): #{Slave.get_number_of_queue_entries(slave, rg_b)}"
)

Connection.close(client_a)
Slave.stop(slave)
IO.puts("Multi-group routing demo finished.")
