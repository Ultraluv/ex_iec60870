# End-to-end substation RTU/HMI demonstration.
# Full CS104 Server + Client + File Transfer + Telemetry observability demo.
# Run with: mix run demos/substation_demo.exs

alias IEC60870.ASDU
alias IEC60870.CS104.{Connection, MasterConnection, Slave}
alias IEC60870.IO.{Control, Monitoring}

:telemetry.attach_many(
  "substation-demo-telemetry",
  [[:iec60870, :cs104, :connection_event], [:iec60870, :cs104, :asdu]],
  fn event, _meas, meta, _cfg ->
    IO.puts("[Telemetry] #{inspect(event)} -> #{inspect(Map.drop(meta, [:asdu]))}")
  end,
  nil
)

IO.puts("=== Starting IEC 60870-5-104 Substation Bay Demo ===")

{:ok, server} =
  Slave.start_link(
    port: 0,
    interrogation_handler: fn conn, asdu, qoi ->
      IO.puts("[RTU] General Interrogation (QOI=#{qoi})")
      MasterConnection.send_act_con(conn, asdu, false)

      snapshot = [
        Monitoring.single_point(1001, true, 0x00),
        Monitoring.double_point(1002, :on, 0x00)
      ]

      MasterConnection.send_asdu(
        conn,
        ASDU.new(:m_sp_na_1, cot: :interrogated_by_station, ca: asdu.ca, objects: [hd(snapshot)])
      )

      MasterConnection.send_asdu(
        conn,
        ASDU.new(:m_me_nc_1,
          cot: :interrogated_by_station,
          ca: asdu.ca,
          objects: [Monitoring.measured_value_short(2001, 49.98, 0x00)]
        )
      )

      MasterConnection.send_act_term(conn, asdu)
      true
    end,
    asdu_handler: fn conn, asdu ->
      case asdu.type_id do
        :c_sc_na_1 ->
          [sc | _] = asdu.objects
          IO.puts("[RTU] Executed breaker command IOA=#{sc.ioa}, state=#{sc.state}")
          MasterConnection.send_act_con(conn, asdu, false)
          true

        _ ->
          false
      end
    end
  )

{:ok, port} = Slave.get_port(server)

{:ok, hmi} =
  Connection.start_link(
    host: "127.0.0.1",
    port: port,
    asdu_handler: fn _conn, asdu ->
      IO.puts("[HMI] Received #{asdu.type_id} (COT=#{asdu.cot}, objects=#{length(asdu.objects)})")
    end
  )

:ok = Connection.connect(hmi)
:ok = Connection.send_start_dt(hmi)
Process.sleep(100)

:ok = Connection.send_interrogation_command(hmi, :activation, 1, 20)
Process.sleep(200)

:ok = Connection.send_process_command(hmi, :activation, 1, Control.single_command(3001, true, false, 0))
Process.sleep(200)

spont =
  ASDU.new(:m_me_nc_1,
    cot: :spontaneous,
    ca: 1,
    objects: [Monitoring.measured_value_short(2001, 50.02, 0x00)]
  )

:ok = Slave.enqueue_asdu(server, spont)
Process.sleep(200)

Connection.close(hmi)
Slave.stop(server)
IO.puts("Substation demo completed cleanly.")
