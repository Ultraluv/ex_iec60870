defmodule IEC60870.CS101EnhancementsTest do
  use ExUnit.Case, async: false

  alias IEC60870.{ASDU, LinkLayerParameters}
  alias IEC60870.CS101.{Master, Slave}
  alias IEC60870.CS101.Transport.VirtualBus
  alias IEC60870.CS104.Connection, as: CS104Connection
  alias IEC60870.CS104.MasterConnection
  alias IEC60870.CS104.Slave, as: CS104Slave
  alias IEC60870.IO.Monitoring
  alias IEC60870.Types.CPTime.CP56Time2a

  defmodule FakeUART do
    use GenServer

    def start_link do
      GenServer.start_link(__MODULE__, %{})
    end

    def open(pid, port_name, opts) do
      GenServer.call(pid, {:open, self(), port_name, opts})
    end

    def write(pid, data) do
      GenServer.call(pid, {:write, data})
    end

    def close(pid) do
      GenServer.call(pid, :close)
    end

    def stop(pid) do
      GenServer.stop(pid, :normal)
    end

    @impl true
    def init(_) do
      {:ok, %{owner: nil, port: nil, peer_table: nil, tracker: nil}}
    end

    @impl true
    def handle_call({:open, caller, port_name, opts}, _from, state) do
      tracker = Keyword.get(opts, :tracker)

      case Keyword.get(opts, :open_result, :ok) do
        :ok ->
          if tracker, do: send(tracker, {:fake_uart_opened, self(), port_name, opts})

          if bus = Keyword.get(opts, :bridge_bus) do
            send(bus, {:register_uart, port_name, self(), caller})
          end

          {:reply, :ok,
           %{
             state
             | owner: caller,
               port: port_name,
               peer_table: Keyword.get(opts, :bridge_bus),
               tracker: tracker
           }}

        {:error, reason} ->
          {:reply, {:error, reason}, %{state | tracker: tracker}}
      end
    end

    def handle_call({:write, data}, _from, state) do
      if state.peer_table do
        send(state.peer_table, {:uart_tx, self(), data})
      end

      {:reply, :ok, state}
    end

    def handle_call(:close, _from, state) do
      if state.tracker, do: send(state.tracker, {:fake_uart_closed, self(), state.port})
      {:reply, :ok, state}
    end

    @impl true
    def terminate(_reason, state) do
      if state.tracker, do: send(state.tracker, {:fake_uart_stopped, self(), state.port})
      :ok
    end
  end

  defp attach_telemetry(events) do
    handler_id = "test-enhancements-#{System.unique_integer([:positive])}"
    parent = self()

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        &__MODULE__.forward_telemetry/4,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    handler_id
  end

  def forward_telemetry(event, measurements, metadata, owner) do
    send(owner, {:telemetry_event, event, measurements, metadata})
  end

  # =========================================================================
  # ISSUE-04: Explicit slave_address & optional built-in unbalanced polling
  # =========================================================================

  describe "ISSUE-04: CS101 unbalanced explicit slave_address and auto_poll_ms" do
    test "concurrent interrogation commands with explicit slave_address route accurately without cross-talk" do
      {:ok, bus} = VirtualBus.start_link()
      on_exit(fn -> if Process.alive?(bus), do: GenServer.stop(bus) end)

      parent = self()
      ll_params = %LinkLayerParameters{address_length: 1, timeout_for_ack: 300}

      {:ok, s1} =
        Slave.start_link(
          transport: {VirtualBus, bus},
          mode: :unbalanced,
          link_address: 1,
          ll_params: ll_params,
          tick_interval_ms: 10,
          interrogation_handler: fn conn, asdu, qoi ->
            send(parent, {:slave_gi, 1, asdu.ca, qoi})
            MasterConnection.send_act_con(conn, asdu)

            reply =
              ASDU.new(:interrogated_by_station, 10,
                information_objects: [Monitoring.single_point(100, true, 0)]
              )

            MasterConnection.send_asdu(conn, reply)
            MasterConnection.send_act_term(conn, asdu)
            true
          end
        )

      {:ok, s2} =
        Slave.start_link(
          transport: {VirtualBus, bus},
          mode: :unbalanced,
          link_address: 2,
          ll_params: ll_params,
          tick_interval_ms: 10,
          interrogation_handler: fn conn, asdu, qoi ->
            send(parent, {:slave_gi, 2, asdu.ca, qoi})
            MasterConnection.send_act_con(conn, asdu)

            reply =
              ASDU.new(:interrogated_by_station, 20,
                information_objects: [Monitoring.single_point(200, false, 0)]
              )

            MasterConnection.send_asdu(conn, reply)
            MasterConnection.send_act_term(conn, asdu)
            true
          end
        )

      {:ok, master} =
        Master.start_link(
          transport: {VirtualBus, bus},
          mode: :unbalanced,
          ll_params: ll_params,
          slaves: [1, 2],
          slave_address: 1,
          tick_interval_ms: 10,
          auto_poll_ms: 30,
          owner: parent
        )

      on_exit(fn ->
        for p <- [master, s1, s2], Process.alive?(p), do: GenServer.stop(p)
      end)

      assert_receive {:iec60870_cs101_master, ^master, {:link_state, 1, :available}}, 2_000
      assert_receive {:iec60870_cs101_master, ^master, {:link_state, 2, :available}}, 2_000

      # Fire commands concurrently for different slaves without calling use_slave_address
      t1 = Task.async(fn -> Master.send_interrogation_command(master, :activation, 10, 20, 1) end)
      t2 = Task.async(fn -> Master.send_interrogation_command(master, :activation, 20, 20, 2) end)
      assert :ok = Task.await(t1)
      assert :ok = Task.await(t2)

      assert_receive {:slave_gi, 1, 10, 20}, 2_000
      assert_receive {:slave_gi, 2, 20, 20}, 2_000

      assert_receive {:iec60870_cs101_master, ^master,
                      {:asdu, 1, %ASDU{ca: 10, cot: :interrogated_by_station}}},
                     2_000

      assert_receive {:iec60870_cs101_master, ^master,
                      {:asdu, 2, %ASDU{ca: 20, cot: :interrogated_by_station}}},
                     2_000

      # Verify spontaneous Class 1 delivery from both slaves is picked up automatically via auto_poll_ms
      spont1 =
        ASDU.new(:spontaneous, 10, information_objects: [Monitoring.single_point(101, true, 0)])

      spont2 =
        ASDU.new(:spontaneous, 20, information_objects: [Monitoring.single_point(201, true, 0)])

      :ok = Slave.enqueue_user_data_class_1(s1, spont1)
      :ok = Slave.enqueue_user_data_class_1(s2, spont2)

      assert_receive {:iec60870_cs101_master, ^master,
                      {:asdu, 1, %ASDU{ca: 10, cot: :spontaneous}}},
                     2_000

      assert_receive {:iec60870_cs101_master, ^master,
                      {:asdu, 2, %ASDU{ca: 20, cot: :spontaneous}}},
                     2_000

      # Also check optional slave_address on remaining helper commands
      assert :ok = Master.send_counter_interrogation_command(master, :activation, 20, 5, 2)
      assert :ok = Master.send_read_command(master, 20, 200, 2)
      assert :ok = Master.send_clock_sync_command(master, 20, CP56Time2a.new(), 2)
      assert :ok = Master.send_test_command(master, 20, 2)
    end
  end

  # =========================================================================
  # ISSUE-05: CS101 Master / Slave built-in managed UART lifecycle
  # =========================================================================

  describe "ISSUE-05: CS101 Master / Slave managed UART lifecycle" do
    test "open failure emits transport telemetry with stage: :open, result: :error" do
      Process.flag(:trap_exit, true)
      attach_telemetry([[:iec60870, :cs101, :transport]])

      assert {:error, :enoent} =
               Master.start_link(
                 tty: "/dev/ttyFAKE0",
                 uart_opts: [uart_module: FakeUART, open_result: {:error, :enoent}]
               )

      assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                      %{
                        protocol: :cs101,
                        role: :master,
                        transport: :uart,
                        port_name: "/dev/ttyFAKE0",
                        stage: :open,
                        result: :error,
                        reason: :enoent
                      }},
                     1_000

      assert {:error, :enoent} =
               Slave.start_link(
                 tty: "/dev/ttyFAKE1",
                 uart_opts: [uart_module: FakeUART, open_result: {:error, :enoent}]
               )

      assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                      %{
                        protocol: :cs101,
                        role: :slave,
                        transport: :uart,
                        port_name: "/dev/ttyFAKE1",
                        stage: :open,
                        result: :error,
                        reason: :enoent
                      }},
                     1_000
    end

    test "managed tty handles TX/RX, IO error telemetry & owner notification, and releases UART on stop" do
      attach_telemetry([[:iec60870, :cs101, :transport], [:iec60870, :cs101, :link_state]])
      parent = self()

      bridge =
        spawn_link(fn ->
          bridge_loop(%{})
        end)

      on_exit(fn -> if Process.alive?(bridge), do: Process.exit(bridge, :kill) end)

      ll_params = %LinkLayerParameters{address_length: 1, timeout_for_ack: 300}

      {:ok, slave} =
        Slave.start_link(
          tty: "/dev/ttyS_SLAVE",
          uart_opts: [
            uart_module: FakeUART,
            speed: 19_200,
            parity: :even,
            bridge_bus: bridge,
            tracker: parent
          ],
          mode: :unbalanced,
          link_address: 1,
          ll_params: ll_params,
          tick_interval_ms: 10,
          owner: parent
        )

      {:ok, master} =
        Master.start_link(
          tty: "/dev/ttyS_MASTER",
          uart_opts: [
            uart_module: FakeUART,
            speed: 19_200,
            parity: :even,
            bridge_bus: bridge,
            tracker: parent
          ],
          mode: :unbalanced,
          ll_params: ll_params,
          slaves: [1],
          slave_address: 1,
          auto_poll_ms: 30,
          tick_interval_ms: 10,
          owner: parent
        )

      assert_receive {:fake_uart_opened, slave_uart, "/dev/ttyS_SLAVE", _}, 1_000
      assert_receive {:fake_uart_opened, master_uart, "/dev/ttyS_MASTER", _}, 1_000

      # Link comes up and spontaneous data flows over managed UART without any external forwarding
      assert_receive {:iec60870_cs101_master, ^master, {:link_state, 1, :available}}, 2_000

      asdu = ASDU.new(:spontaneous, 1, information_objects: [Monitoring.single_point(1, true, 0)])
      :ok = Slave.enqueue_user_data_class_1(slave, asdu)

      assert_receive {:iec60870_cs101_master, ^master,
                      {:asdu, 1, %ASDU{ca: 1, cot: :spontaneous}}},
                     2_000

      # Simulate UART I/O error on master and slave
      send(master, {:circuits_uart, "/dev/ttyS_MASTER", {:error, :eio}})
      send(slave, {:circuits_uart, "/dev/ttyS_SLAVE", {:error, :eio}})

      assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                      %{
                        protocol: :cs101,
                        role: :master,
                        stage: :io_error,
                        result: :error,
                        reason: :eio
                      }},
                     1_000

      assert_receive {:iec60870_cs101_master, ^master, {:link_state, 1, :error}}, 1_000
      assert_receive {:iec60870_cs101_master, ^master, {:transport_error, :eio}}, 1_000

      assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                      %{
                        protocol: :cs101,
                        role: :slave,
                        stage: :io_error,
                        result: :error,
                        reason: :eio
                      }},
                     1_000

      assert_receive {:iec60870_cs101_slave, ^slave, {:link_state, 1, :error}}, 1_000
      assert_receive {:iec60870_cs101_slave, ^slave, {:transport_error, :eio}}, 1_000

      # Stopping master & slave closes and stops their managed UART processes
      :ok = GenServer.stop(master)
      :ok = GenServer.stop(slave)

      assert_receive {:fake_uart_closed, ^master_uart, "/dev/ttyS_MASTER"}, 1_000
      assert_receive {:fake_uart_stopped, ^master_uart, "/dev/ttyS_MASTER"}, 1_000
      assert_receive {:fake_uart_closed, ^slave_uart, "/dev/ttyS_SLAVE"}, 1_000
      assert_receive {:fake_uart_stopped, ^slave_uart, "/dev/ttyS_SLAVE"}, 1_000
      refute Process.alive?(master_uart)
      refute Process.alive?(slave_uart)
    end
  end

  # =========================================================================
  # ISSUE-06: telemetry_context passthrough across CS101 & CS104
  # =========================================================================

  describe "ISSUE-06: telemetry_context passthrough" do
    test "CS101 and CS104 propagate telemetry_context without overwriting native result" do
      attach_telemetry([
        [:iec60870, :cs101, :transport],
        [:iec60870, :cs101, :frame_send],
        [:iec60870, :cs104, :connection_event]
      ])

      {:ok, bus} = VirtualBus.start_link()
      on_exit(fn -> safe_stop(bus) end)

      {:ok, master} =
        Master.start_link(
          transport: {VirtualBus, bus},
          mode: :balanced,
          telemetry_context: %{channel_id: "ch1", config_revision: 3, result: :spoofed}
        )

      on_exit(fn -> safe_stop(master) end)

      assert_receive {:telemetry_event, [:iec60870, :cs101, :transport], _,
                      %{
                        channel_id: "ch1",
                        config_revision: 3,
                        stage: :attach,
                        result: :ok
                      }},
                     1_000

      # CS104 Slave + Connection
      {:ok, slave} =
        CS104Slave.start_link(
          local_ip: "127.0.0.1",
          port: 0,
          telemetry_context: %{channel_id: "srv1", config_revision: 7, result: :spoofed}
        )

      on_exit(fn -> safe_stop(slave) end)

      {:ok, port} = :inet.port(:sys.get_state(slave).listen_socket)

      {:ok, conn} =
        CS104Connection.start_link(
          host: "127.0.0.1",
          port: port,
          telemetry_context: %{channel_id: "cli1", config_revision: 5, result: :spoofed}
        )

      on_exit(fn -> safe_stop(conn) end)

      assert :ok = CS104Connection.connect(conn)

      assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                      %{
                        role: :client,
                        channel_id: "cli1",
                        config_revision: 5,
                        result: :ok
                      }},
                     1_000

      assert_receive {:telemetry_event, [:iec60870, :cs104, :connection_event], _,
                      %{
                        role: :server,
                        channel_id: "srv1",
                        config_revision: 7,
                        result: :ok
                      }},
                     1_000
    end
  end

  defp safe_stop(pid) when is_pid(pid) do
    try do
      if Process.alive?(pid), do: GenServer.stop(pid)
    catch
      :exit, _ -> :ok
    end
  end

  defp bridge_loop(endpoints) do
    receive do
      {:register_uart, port, uart_pid, owner_pid} ->
        bridge_loop(Map.put(endpoints, uart_pid, {port, owner_pid}))

      {:uart_tx, from_uart, data} ->
        Enum.each(endpoints, fn {uart_pid, {port, owner_pid}} ->
          if uart_pid != from_uart do
            send(owner_pid, {:circuits_uart, port, data})
          end
        end)

        bridge_loop(endpoints)
    end
  end
end
