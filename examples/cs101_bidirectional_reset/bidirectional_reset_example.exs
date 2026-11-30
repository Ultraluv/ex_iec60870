#!/usr/bin/env elixir
# examples/cs101_bidirectional_reset/bidirectional_reset_example.exs
# Demonstrates master-first bidirectional link reset (`initiate_link: :after_remote_reset`)
# in CS101 Balanced Mode.
# Run with: mix run examples/cs101_bidirectional_reset/bidirectional_reset_example.exs

alias IEC60870.ASDU
alias IEC60870.CS101.{Master, Slave}
alias IEC60870.CS101.Transport.VirtualBus
alias IEC60870.IO.Monitoring

IO.puts("=================================================================")
IO.puts(" IEC 60870-5-101 Balanced Master-First Bidirectional Reset Demo")
IO.puts("=================================================================")

{:ok, bus} = VirtualBus.start_link()

# Slave waits passively for Master's FC=9 -> FC=0, then initiates its own FC=9 -> FC=0
{:ok, slave} =
  Slave.start_link(
    transport: {VirtualBus, bus},
    mode: :balanced,
    link_address: 1,
    other_station_address: 1,
    dir: false,
    initiate_link: :after_remote_reset,
    auto_link_test: false,
    link_state_handler: fn _s, _addr, state ->
      IO.puts("[Slave] Link state changed to #{state}")
    end,
    interrogation_handler: fn conn, asdu, _qoi ->
      Slave.send_act_con(conn, asdu, false)
      io = Monitoring.single_point(100, true, 0x00)
      resp = ASDU.new(:m_sp_na_1, cot: :interrogated_by_station, ca: asdu.ca, objects: [io])
      Slave.enqueue_user_data_class_1(conn, resp)
      Slave.send_act_term(conn, asdu)
      true
    end
  )

{:ok, master} =
  Master.start_link(
    transport: {VirtualBus, bus},
    mode: :balanced,
    own_address: 1,
    slave_address: 1,
    dir: true,
    link_state_handler: fn _m, _addr, state ->
      IO.puts("[Master] Link state changed to #{state}")
    end,
    asdu_handler: fn _m, _addr, asdu ->
      IO.puts("[Master] ASDU received: #{asdu.type_id}, COT=#{asdu.cot}")
    end
  )

Process.sleep(500)

IO.puts("[Master] Sending General Interrogation...")
:ok = Master.send_interrogation_command(master, :activation, 1, 20)
Process.sleep(300)

IO.puts("[Slave] Sending spontaneous event...")

spont =
  ASDU.new(:m_sp_na_1,
    cot: :spontaneous,
    ca: 1,
    objects: [Monitoring.single_point(200, true, 0x00)]
  )

:ok = Slave.enqueue_user_data_class_1(slave, spont)
Process.sleep(300)

Master.stop(master)
Slave.stop(slave)
IO.puts("Bidirectional reset demo finished.")
