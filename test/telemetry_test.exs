defmodule IEC60870.TelemetryTest do
  use ExUnit.Case, async: false

  alias IEC60870.ASDU
  alias IEC60870.CS104.{Connection, MasterConnection, Slave}
  alias IEC60870.IO.Monitoring

  test "CS104 emits Telemetry events for raw_message, connection_event, and asdu" do
    test_pid = self()

    # Define event handler attaching to telemetry
    events = [
      [:iec60870, :cs104, :raw_message],
      [:iec60870, :cs104, :connection_event],
      [:iec60870, :cs104, :asdu]
    ]

    handler_id = "test-telemetry-handler-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      events,
      fn event_name, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event_name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
    end)

    {:ok, slave} =
      Slave.start_link(
        port: 0,
        interrogation_handler: fn conn, asdu, _qoi ->
          MasterConnection.send_act_con(conn, asdu, false)
          io = Monitoring.single_point(101, true, 0x00)

          resp =
            ASDU.new(:m_sp_na_1,
              cot: :interrogated_by_station,
              ca: asdu.ca,
              information_objects: [io]
            )

          MasterConnection.send_asdu(conn, resp)
          MasterConnection.send_act_term(conn, asdu)
          true
        end
      )

    {:ok, port} = Slave.get_port(slave)

    {:ok, conn} =
      Connection.start_link(
        host: "127.0.0.1",
        port: port,
        owner: test_pid
      )

    assert :ok = Connection.connect(conn)

    # 1. Connection event
    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _measurements,
                    %{event: :opened}},
                   2000

    assert :ok = Connection.send_start_dt(conn)
    assert_receive {:iec60870_cs104, ^conn, {:connection_event, :startdt_con_received}}, 2000

    refute_receive {:telemetry_event, [:iec60870, :cs104, :raw_message], _, _}
    IEC60870.Telemetry.set_raw_frame_owner(self())
    on_exit(fn -> IEC60870.Telemetry.set_raw_frame_owner(nil) end)

    assert :ok = Connection.send_interrogation_command(conn, :activation, 1, 20)

    # 2. Raw message event (sent or received interrogation)
    assert_receive {:telemetry_event, [:iec60870, :cs104, :raw_message], %{byte_size: size},
                    %{direction: _dir, transport: :tcp, redacted?: false, bytes: bytes}},
                   2000

    assert size == byte_size(bytes) and size > 0

    # 3. ASDU event (e.g., activation_con, interrogated_by_station, activation_termination)
    assert_receive {:telemetry_event, [:iec60870, :cs104, :asdu], %{count: 1},
                    %{type_id: :c_ic_na_1, cot: :activation}},
                   2000

    assert_receive {:telemetry_event, [:iec60870, :cs104, :asdu], %{count: 1},
                    %{type_id: :m_sp_na_1, cot: :interrogated_by_station}},
                   2000

    Connection.close(conn)
    Slave.stop(slave)
  end

  test "P1 CS104 telemetry: connect failure reason, STARTDT/STOPDT transitions, and close reason with unacked_count" do
    test_pid = self()
    handler_id = "test-p1-cs104-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:iec60870, :cs104, :connection_event],
      fn event_name, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event_name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # 1. Connect refused -> emits :failed with stage: :tcp_connect, result: :error, reason: :econnrefused, duration
    {:ok, closed_sock} = :gen_tcp.listen(0, [:binary])
    {:ok, unused_port} = :inet.port(closed_sock)
    :gen_tcp.close(closed_sock)

    {:ok, failed_conn} = Connection.start_link(host: "127.0.0.1", port: unused_port)
    assert {:error, :econnrefused} = Connection.connect(failed_conn)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], %{duration: dur},
                    %{
                      protocol: :cs104,
                      role: :client,
                      event: :failed,
                      stage: :tcp_connect,
                      result: :error,
                      reason: :econnrefused
                    }},
                   2000

    assert is_integer(dur) and dur >= 0

    # 2. Successful connect + STARTDT + STOPDT + peer close
    {:ok, slave} = Slave.start_link(port: 0)
    {:ok, port} = Slave.get_port(slave)
    {:ok, conn} = Connection.start_link(host: "127.0.0.1", port: port)

    assert :ok = Connection.connect(conn)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], %{duration: _},
                    %{
                      protocol: :cs104,
                      role: :client,
                      event: :opened,
                      stage: :tcp_connect,
                      result: :ok,
                      state: :inactive
                    }},
                   2000

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                    %{
                      protocol: :cs104,
                      role: :server,
                      event: :opened,
                      stage: :tcp_accept,
                      result: :ok
                    }},
                   2000

    assert :ok = Connection.send_start_dt(conn)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                    %{
                      role: :client,
                      event: :startdt_pending,
                      procedure: :startdt,
                      result: :pending,
                      state: :waiting_for_startdt_con
                    }},
                   2000

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                    %{
                      role: :client,
                      event: :startdt_con_received,
                      procedure: :startdt,
                      result: :ok,
                      previous_state: :waiting_for_startdt_con,
                      state: :active
                    }},
                   2000

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                    %{
                      role: :server,
                      event: :activated,
                      procedure: :startdt,
                      result: :ok
                    }},
                   2000

    assert :ok = Connection.send_stop_dt(conn)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                    %{
                      role: :client,
                      event: :stopdt_con_received,
                      procedure: :stopdt,
                      result: :ok,
                      state: :inactive
                    }},
                   2000

    # Local close emits :closed once with reason: :local_close and unacked_count
    assert :ok = Connection.close(conn)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], %{unacked_count: 0},
                    %{
                      role: :client,
                      event: :closed,
                      stage: :close,
                      reason: :local_close
                    }},
                   2000

    # Server sees peer_closed with preserved peer tuple
    assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], %{unacked_count: 0},
                    %{
                      role: :server,
                      event: :closed,
                      reason: :peer_closed,
                      peer: {"127.0.0.1", _}
                    }},
                   2000

    Slave.stop(slave)
  end

  test "P1 CS101 telemetry: link_state previous_state/reason and transport attach/open" do
    alias IEC60870.CS101.{Master, Slave}
    alias IEC60870.CS101.Transport.{UART, VirtualBus}

    test_pid = self()
    handler_id = "test-p1-cs101-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [[:iec60870, :cs101, :link_state], [:iec60870, :cs101, :transport]],
      fn event_name, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event_name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # 1. UART open when Circuits.UART is not loaded emits transport open error
    assert {:error, :circuits_uart_not_available} = UART.open("/dev/ttyUSB0")

    assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], %{duration: _},
                    %{
                      protocol: :cs101,
                      transport: :uart,
                      port_name: "/dev/ttyUSB0",
                      stage: :open,
                      result: :error,
                      reason: :circuits_uart_not_available
                    }},
                   2000

    # 2. CS101 unbalanced Master <-> Slave emits transport :attach and enriched :link_state
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        link_address: 1,
        tick_interval_ms: 10
      )

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        slaves: [1],
        slave_address: 1,
        tick_interval_ms: 10
      )

    assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                    %{protocol: :cs101, role: :master, stage: :attach, result: :ok}},
                   2000

    assert_receive {:telemetry_event, [:iec60870, :cs101, :link_state], %{retry_count: 0},
                    %{
                      protocol: :cs101,
                      role: :master,
                      address: 1,
                      previous_state: :busy,
                      link_state: :available
                    }},
                   2000

    Master.stop(master)
    Slave.stop(slave)
  end

  test "P2 CS104 telemetry: frame_send, window full/rejected/recovered, queue overflow, and decode_error" do
    alias IEC60870.APCIParameters
    alias IEC60870.CS104.Frame

    test_pid = self()
    handler_id = "test-p2-cs104-#{System.unique_integer([:positive])}"

    events = [
      [:iec60870, :cs104, :frame_send],
      [:iec60870, :cs104, :window],
      [:iec60870, :cs104, :queue],
      [:iec60870, :cs104, :decode_error]
    ]

    :telemetry.attach_many(
      handler_id,
      events,
      fn event_name, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event_name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # 1. Queue overflow on Slave (max_low_prio_queue_size: 1)
    {:ok, slave} =
      Slave.start_link(
        port: 0,
        max_low_prio_queue_size: 1,
        apci_params: %APCIParameters{k: 2, w: 1}
      )

    {:ok, port} = Slave.get_port(slave)

    asdu =
      ASDU.new(:m_sp_na_1,
        cot: :spontaneous,
        ca: 1,
        objects: [Monitoring.single_point(1, true, 0)]
      )

    Slave.enqueue_asdu(slave, asdu)
    Slave.enqueue_asdu(slave, asdu)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :queue],
                    %{queue_size: 1, dropped_count: 1},
                    %{protocol: :cs104, role: :server, queue: :low_prio, event: :overflow_drop}},
                   2000

    # 2. Client window full / rejected / recovered against a raw TCP server (k = 1)
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true])
    {:ok, raw_port} = :inet.port(lsock)

    {:ok, conn} =
      Connection.start_link(
        host: "127.0.0.1",
        port: raw_port,
        owner: test_pid,
        apci_params: %APCIParameters{k: 1, w: 1}
      )

    accept_task =
      Task.async(fn ->
        {:ok, s} = :gen_tcp.accept(lsock, 2000)
        {:ok, _startdt} = :gen_tcp.recv(s, 6, 2000)
        {:ok, startdt_con} = Frame.encode({:u_frame, :startdt_con})
        :ok = :gen_tcp.send(s, startdt_con)
        :ok = :gen_tcp.controlling_process(s, test_pid)
        s
      end)

    assert :ok = Connection.connect(conn)
    assert :ok = Connection.send_start_dt(conn)
    srv_sock = Task.await(accept_task, 3000)
    assert_receive {:iec60870_cs104, ^conn, {:connection_event, :startdt_con_received}}, 2000

    assert_receive {:telemetry_event, [:iec60870, :cs104, :frame_send],
                    %{byte_count: 6, duration: _},
                    %{protocol: :cs104, role: :client, frame_type: :u_frame, result: :ok}},
                   2000

    # Send 1st ASDU -> hits k=1 window_full
    assert :ok = Connection.send_asdu(conn, asdu)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :window],
                    %{unacked_count: 1, window_limit: 1},
                    %{protocol: :cs104, role: :client, event: :window_full}},
                   2000

    # Send 2nd ASDU while full -> window_rejected
    assert {:error, :transmit_buffer_full} = Connection.send_asdu(conn, asdu)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :window],
                    %{unacked_count: 1, window_limit: 1},
                    %{
                      protocol: :cs104,
                      role: :client,
                      event: :window_rejected,
                      reason: :transmit_buffer_full
                    }},
                   2000

    # Peer confirms with S-frame N(R)=1 -> window_recovered
    {:ok, s_frame} = Frame.encode({:s_frame, 1})
    :ok = :gen_tcp.send(srv_sock, s_frame)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :window],
                    %{unacked_count: 0, window_limit: 1, released_count: 1},
                    %{protocol: :cs104, role: :client, event: :window_recovered}},
                   2000

    # 3. Invalid APCI bytes on Server -> decode_error (stage: :frame_decode)
    {:ok, bad_sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(bad_sock, <<0xFF, 0x04, 0x00, 0x00, 0x00, 0x00>>)

    assert_receive {:telemetry_event, [:iec60870, :cs104, :decode_error],
                    %{count: 1, byte_count: 6},
                    %{protocol: :cs104, role: :server, stage: :frame_decode}},
                   2000

    :gen_tcp.close(bad_sock)
    :gen_tcp.close(srv_sock)
    :gen_tcp.close(lsock)
    Connection.close(conn)
    Slave.stop(slave)
  end

  test "P2 CS101 telemetry: frame_send failure, decode_error, and slave queue overflow" do
    alias IEC60870.CS101.{Master, Slave}
    alias IEC60870.CS101.Transport.VirtualBus

    defmodule FailingTransport do
      @behaviour IEC60870.CS101.Transport
      def send_data(_handle, _data), do: {:error, :ebadf}
      def close(_handle), do: :ok
    end

    test_pid = self()
    handler_id = "test-p2-cs101-#{System.unique_integer([:positive])}"

    events = [
      [:iec60870, :cs101, :frame_send],
      [:iec60870, :cs101, :decode_error],
      [:iec60870, :cs101, :queue]
    ]

    :telemetry.attach_many(
      handler_id,
      events,
      fn event_name, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event_name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # 1. Failing transport emits frame_send with result: :error, reason: :ebadf
    {:ok, master} =
      Master.start_link(
        transport: {FailingTransport, :fake_port},
        mode: :unbalanced,
        slaves: [1],
        tick_interval_ms: 10
      )

    assert_receive {:telemetry_event, [:iec60870, :cs101, :frame_send],
                    %{byte_count: _, duration: _},
                    %{
                      protocol: :cs101,
                      role: :master,
                      result: :error,
                      reason: :ebadf,
                      frame_type: :fixed_frame
                    }},
                   2000

    Master.stop(master)

    # 2. CS101 Slave queue overflow + frame decode error
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        link_address: 1,
        class_1_queue_size: 1
      )

    asdu =
      ASDU.new(:m_sp_na_1,
        cot: :spontaneous,
        ca: 1,
        objects: [Monitoring.single_point(1, true, 0)]
      )

    Slave.enqueue_user_data_class_1(slave, asdu)
    Slave.enqueue_user_data_class_1(slave, asdu)

    assert_receive {:telemetry_event, [:iec60870, :cs101, :queue],
                    %{queue_size: 1, dropped_count: 1},
                    %{protocol: :cs101, role: :slave, queue: :class_1, event: :overflow_drop}},
                   2000

    # Feed corrupted fixed frame with bad checksum -> decode_error
    send(slave, {:cs101_transport_data, bus, <<0x10, 0x49, 0x01, 0x00, 0x16>>})

    assert_receive {:telemetry_event, [:iec60870, :cs101, :decode_error], %{count: 1},
                    %{protocol: :cs101, role: :slave, stage: :frame_decode}},
                   2000

    Slave.stop(slave)
  end
end
