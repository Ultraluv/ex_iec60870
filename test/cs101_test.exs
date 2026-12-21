defmodule IEC60870.CS101Test do
  use ExUnit.Case, async: true

  alias IEC60870.ASDU
  alias IEC60870.CS101.{Frame, Master, Slave}
  alias IEC60870.CS101.Transport.VirtualBus
  alias IEC60870.IO.Monitoring

  test "CS101.Frame FT 1.2 variable, fixed, and 0xE5 codec and stream deframer" do
    assert {:ok, <<0xE5>>} = Frame.encode(:single_char_ack, 1)
    assert {:ok, :single_char_ack} = Frame.decode(<<0xE5>>, 1)

    ctrl = %{dir: false, prm: true, fcb_or_acd: true, fcv_or_dfc: true, fc: 10}
    assert {:ok, fixed_bin} = Frame.encode({:fixed_frame, ctrl, 2}, 1)
    assert {:ok, {:fixed_frame, ^ctrl, 2}} = Frame.decode(fixed_bin, 1)

    var_ctrl = %{dir: true, prm: true, fcb_or_acd: false, fcv_or_dfc: true, fc: 3}
    assert {:ok, var_bin} = Frame.encode({:variable_frame, var_ctrl, 258, <<10, 20, 30>>}, 2)
    assert {:ok, {:variable_frame, ^var_ctrl, 258, <<10, 20, 30>>}} = Frame.decode(var_bin, 2)

    stream = <<0xE5>> <> fixed_bin <> <<0x10, 0x49>>

    assert {:ok, [:single_char_ack, {:fixed_frame, ^ctrl, 2}], <<0x10, 0x49>>} =
             Frame.extract_frames(stream, 1)
  end

  test "CS101 Unbalanced mode: Master <-> 2 Slaves on VirtualBus with ACD Class 1 & Class 2 polling" do
    test_pid = self()
    {:ok, bus} = VirtualBus.start_link()

    {:ok, _slave1} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        link_address: 1,
        owner: test_pid,
        interrogation_handler: fn conn, asdu, qoi ->
          send(test_pid, {:slave1_gi, qoi})
          Slave.send_act_con(conn, asdu, false)

          io = Monitoring.single_point(100, true, 0x00)

          gi_asdu =
            ASDU.new(:m_sp_na_1,
              cot: :interrogated_by_station,
              ca: asdu.ca,
              information_objects: [io]
            )

          Slave.enqueue_user_data_class_1(conn, gi_asdu)
          Slave.send_act_term(conn, asdu)
          true
        end
      )

    {:ok, slave2} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        link_address: 2,
        owner: test_pid
      )

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        slaves: [1, 2],
        slave_address: 1,
        owner: test_pid,
        tick_interval_ms: 10
      )

    # Wait for both slaves' link layers to reach :available
    assert_receive {:iec60870_cs101_master, ^master, {:link_state, 1, :available}}, 2000
    assert_receive {:iec60870_cs101_master, ^master, {:link_state, 2, :available}}, 2000

    # Send interrogation to Slave 1 -> Slave 1 sets ACD=true in ACK, Master automatically polls Class 1!
    assert :ok = Master.use_slave_address(master, 1)
    assert :ok = Master.send_interrogation_command(master, :activation, 1, 20)

    assert_receive {:slave1_gi, 20}, 2000

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 1, %ASDU{type_id: :c_ic_na_1, cot: :activation_con}}},
                   2000

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 1, %ASDU{type_id: :m_sp_na_1, cot: :interrogated_by_station}}},
                   2000

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 1, %ASDU{type_id: :c_ic_na_1, cot: :activation_termination}}},
                   2000

    # Enqueue Class 2 periodic data on Slave 2 and poll Slave 2
    c2_io = Monitoring.measured_value_scaled(200, 1234, 0x00)
    c2_asdu = ASDU.new(:m_me_nb_1, cot: :periodic, ca: 2, information_objects: [c2_io])
    assert :ok = Slave.enqueue_user_data_class_2(slave2, c2_asdu)

    assert :ok = Master.poll_single_slave(master, 2)

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 2, %ASDU{type_id: :m_me_nb_1, cot: :periodic} = r_asdu}},
                   2000

    assert hd(r_asdu.objects).value == 1234
  end

  test "CS101 Balanced mode: Full-duplex Master <-> Slave bidirectional transmission" do
    test_pid = self()
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        link_address: 1,
        other_station_address: 1,
        dir: false,
        owner: test_pid,
        tick_interval_ms: 10,
        interrogation_handler: fn conn, asdu, _qoi ->
          Slave.send_act_con(conn, asdu, false)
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
        owner: test_pid,
        tick_interval_ms: 10
      )

    assert_receive {:iec60870_cs101_master, ^master, {:link_state, -1, :available}}, 2000
    assert_receive {:iec60870_cs101_slave, ^slave, {:link_state, -1, :available}}, 2000

    # Master sends interrogation
    assert :ok = Master.send_interrogation_command(master, :activation, 1, 20)

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 0, %ASDU{type_id: :c_ic_na_1, cot: :activation_con}}},
                   2000

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 0, %ASDU{type_id: :c_ic_na_1, cot: :activation_termination}}},
                   2000

    # Slave initiates spontaneous Class 1 transmission without polling in Balanced mode!
    spont_io = Monitoring.measured_value_short(555, 99.75, 0x00)
    spont_asdu = ASDU.new(:m_me_nc_1, cot: :spontaneous, ca: 1, information_objects: [spont_io])
    assert :ok = Slave.enqueue_user_data_class_1(slave, spont_asdu)

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 0, %ASDU{type_id: :m_me_nc_1, cot: :spontaneous}}},
                   2000
  end

  test "CS101.Queue ring-buffer oldest-entry overwrite and Class 2 empty -> NACK with ACD -> Class 1 poll" do
    alias IEC60870.CS101.Queue

    # 1. Queue ring-buffer overwrites oldest entry when full (matches cs101_queue.c:114-134)
    q0 = Queue.new(2)

    a1 =
      ASDU.new(:m_sp_na_1, cot: :spontaneous, ca: 1, objects: [Monitoring.single_point(1, true)])

    a2 =
      ASDU.new(:m_sp_na_1, cot: :spontaneous, ca: 1, objects: [Monitoring.single_point(2, true)])

    a3 =
      ASDU.new(:m_sp_na_1, cot: :spontaneous, ca: 1, objects: [Monitoring.single_point(3, true)])

    {:ok, q1} = Queue.enqueue(q0, a1)
    {:ok, q2} = Queue.enqueue(q1, a2)
    assert Queue.full?(q2)
    {:ok, q3} = Queue.enqueue(q2, a3)
    assert Queue.size(q3) == 2
    assert {true, :m_sp_na_1} = Queue.has_waiting_asdu?(q3)

    {:ok, first_out, q4} = Queue.dequeue(q3)
    {:ok, second_out, _q5} = Queue.dequeue(q4)
    assert hd(first_out.objects).ioa == 2
    assert hd(second_out.objects).ioa == 3

    # 2. When Class 2 is empty but Class 1 has data, polling Class 2 (FC=11) returns FC=9 (NACK_NO_DATA)
    # with ACD=true, which triggers Master to automatically poll Class 1 (FC=10) and retrieve the Class 1 ASDU!
    test_pid = self()
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        link_address: 1,
        owner: test_pid
      )

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :unbalanced,
        slaves: [1],
        slave_address: 1,
        owner: test_pid,
        tick_interval_ms: 10
      )

    assert_receive {:iec60870_cs101_master, ^master, {:link_state, 1, :available}}, 2000

    c1_io = Monitoring.single_point(999, true, 0x00)
    c1_asdu = ASDU.new(:m_sp_na_1, cot: :spontaneous, ca: 1, objects: [c1_io])
    assert :ok = Slave.enqueue_user_data_class_1(slave, c1_asdu)

    # Master polls Class 2 (FC=11); Slave has empty Class 2 queue so responds FC=9 with ACD=1,
    # and Master automatically follows up with FC=10 (Class 1 request)!
    assert :ok = Master.request_class_2_data(master, 1)

    assert_receive {:iec60870_cs101_master, ^master,
                    {:asdu, 1, %ASDU{type_id: :m_sp_na_1} = recv}},
                   2000

    assert hd(recv.objects).ioa == 999
  end

  test "Balanced secondary handles duplicate FCB frame by returning ACK without reprocessing data" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    bll = Balanced.new(1, 1, false, %LinkLayerParameters{use_single_char_ack: true})

    app_state = []

    callbacks = %{
      handle_user_data: fn list, data -> list ++ [data] end
    }

    # 1. First frame from Master (dir: true) with FCB = true (matches expected)
    ctrl1 = %{fc: 3, fcb_or_acd: true, fcv_or_dfc: true, prm: true, dir: true}
    frame1 = {:variable_frame, ctrl1, 1, "packet_1"}

    {bll, app_state, replies, _changes} =
      Balanced.handle_frame(bll, frame1, app_state, callbacks, 1000)

    assert replies == [:single_char_ack]
    assert app_state == ["packet_1"]
    assert bll.expected_fcb == false

    # 2. Duplicate retransmitted frame with same FCB = true (mismatch because expected is false)
    {bll, app_state, replies2, _changes} =
      Balanced.handle_frame(bll, frame1, app_state, callbacks, 1100)

    # Secondary MUST acknowledge to stop sender retransmissions!
    assert replies2 == [:single_char_ack]
    # And MUST NOT re-deliver duplicate user data to application callback!
    assert app_state == ["packet_1"]
    # Expected FCB remains false
    assert bll.expected_fcb == false
  end

  test "Unbalanced secondary handles FC=2 (Test function for link) and FC=1 (Reset user process)" do
    alias IEC60870.CS101.LinkLayer.SecondaryUnbalanced
    alias IEC60870.LinkLayerParameters

    sll = SecondaryUnbalanced.new(1, %LinkLayerParameters{use_single_char_ack: true})

    callbacks = %{
      is_class_1_available: fn st -> st.has_c1 end,
      pop_class_1_data: fn st -> {nil, st} end,
      pop_class_2_data: fn st -> {nil, st} end,
      handle_user_data: fn st, _ud, _bcast -> st end,
      reset_cu_received: fn st, _only_fcb -> %{st | reset_called: true} end
    }

    app_state = %{has_c1: false, reset_called: false}

    # 1. Primary sends FC=2 (TEST_FUNCTION_FOR_LINK) with FCB=true, FCV=true
    ctrl_test = %{fc: 2, fcb_or_acd: true, fcv_or_dfc: true, prm: true, dir: false}
    frame_test = {:fixed_frame, ctrl_test, 1}

    {sll, app_state, replies, _changes} =
      SecondaryUnbalanced.handle_frame(sll, frame_test, app_state, callbacks, 1000)

    # When no class 1 is available and single char ack is enabled, reply :single_char_ack
    assert replies == [:single_char_ack]
    assert sll.expected_fcb == false

    # 2. When Class 1 data is available, FC=2 must reply with fixed frame carrying ACD=true
    app_state = %{app_state | has_c1: true}
    ctrl_test2 = %{fc: 2, fcb_or_acd: false, fcv_or_dfc: true, prm: true, dir: false}
    frame_test2 = {:fixed_frame, ctrl_test2, 1}

    {sll, app_state, replies2, _changes} =
      SecondaryUnbalanced.handle_frame(sll, frame_test2, app_state, callbacks, 1100)

    assert [
             {:fixed_frame, %{fc: 0, fcb_or_acd: true, fcv_or_dfc: false, prm: false}, 1}
           ] = replies2

    assert sll.expected_fcb == true

    # 3. Primary sends FC=1 (RESET_USER_PROCESS)
    ctrl_reset = %{fc: 1, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}
    frame_reset = {:fixed_frame, ctrl_reset, 1}

    {sll, app_state, replies3, _changes} =
      SecondaryUnbalanced.handle_frame(sll, frame_reset, app_state, callbacks, 1200)

    assert replies3 == [:single_char_ack]
    assert app_state.reset_called == true
    assert sll.expected_fcb == true
  end

  test "CS101 Balanced mode role-based initialization and heartbeat behavior" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{use_single_char_ack: true}

    # 1. Slave (dir: false) starts in :pll_wait_remote_init and produces NO management frames
    slave_bll = Balanced.new(1, 1, false, ll_params, 1000)
    assert slave_bll.primary_state == :pll_wait_remote_init

    pop_fun = fn st -> {nil, st} end
    {slave_bll, _app, frames, _changes} = Balanced.run(slave_bll, %{}, pop_fun, 1000)
    assert frames == []

    # 2. Master (dir: true) starts in :pll_idle and initiates link status inquiry FC=9
    master_bll = Balanced.new(1, 1, true, ll_params, 1000)
    assert master_bll.primary_state == :pll_idle

    {master_bll, _app, [frame_fc9], _changes} = Balanced.run(master_bll, %{}, pop_fun, 1000)
    assert {:fixed_frame, %{fc: 9, dir: true, prm: true}, 1} = frame_fc9
    assert master_bll.primary_state == :pll_execute_request_status_of_link

    # 3. Slave receives FC=0 (Reset remote link) -> transitions to :pll_link_layers_available and :available
    ctrl_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: true}
    frame_fc0 = {:fixed_frame, ctrl_fc0, 1}
    callbacks = %{handle_user_data: fn st, _ud -> st end}

    {slave_bll, _app, [ack_reply], changes} =
      Balanced.handle_frame(slave_bll, frame_fc0, %{}, callbacks, 1050)

    assert ack_reply == :single_char_ack
    assert changes == [{-1, :available}]
    assert slave_bll.primary_state == :pll_link_layers_available

    # 4. Idle timeout check: Slave (dir: false) must NOT send FC=2 on idle timeout
    {slave_bll2, _app, idle_frames_slave, _} =
      Balanced.run(slave_bll, %{}, pop_fun, 3000)

    assert idle_frames_slave == []
    assert slave_bll2.send_link_test == false

    # 5. Master (dir: true) in :pll_link_layers_available triggers FC=2 on idle timeout
    master_avail = %{
      master_bll
      | primary_state: :pll_link_layers_available,
        last_received_msg: 1000
    }

    {master_avail2, _app, [frame_test], _} =
      Balanced.run(master_avail, %{}, pop_fun, 3000)

    assert {:fixed_frame, %{fc: 2, dir: true, prm: true}, 1} = frame_test
    assert master_avail2.primary_state == :pll_execute_service_send_confirm
  end

  test "CS101 Balanced mode supports configurable bidirectional link reset without short-circuiting Master init" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{use_single_char_ack: true}
    pop_fun = fn st -> {nil, st} end
    callbacks = %{handle_user_data: fn st, _ud -> st end}

    # 1. Master (dir: true) in :pll_idle receives FC=0 from remote first -> must NOT skip its own init
    master_bll = Balanced.new(1, 1, true, ll_params, 1000)
    assert master_bll.primary_state == :pll_idle

    ctrl_slave_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

    {master_bll, _app, [ack_to_slave], changes} =
      Balanced.handle_frame(master_bll, {:fixed_frame, ctrl_slave_fc0, 1}, %{}, callbacks, 1000)

    assert ack_to_slave == :single_char_ack
    assert changes == []
    assert master_bll.expected_fcb == true
    assert master_bll.primary_state == :pll_idle

    # Master still initiates its own FC=9 -> FC=0 handshake
    {_master_bll, _app, [master_fc9], _} = Balanced.run(master_bll, %{}, pop_fun, 1010)
    assert {:fixed_frame, %{fc: 9, dir: true, prm: true}, 1} = master_fc9

    # 2. Slave configured with initiate_link: true, auto_link_test: false (bidirectional reset, master-only heartbeat)
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        link_address: 1,
        other_station_address: 1,
        dir: false,
        initiate_link: true,
        auto_link_test: false,
        idle_timeout: 1000,
        owner: self(),
        tick_interval_ms: 10
      )

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        own_address: 1,
        slave_address: 1,
        dir: true,
        idle_timeout: 1000,
        owner: self(),
        tick_interval_ms: 10
      )

    assert_receive {:iec60870_cs101_master, ^master, {:link_state, -1, :available}}, 2000
    assert_receive {:iec60870_cs101_slave, ^slave, {:link_state, -1, :available}}, 2000

    Master.stop(master)
    Slave.stop(slave)
  end

  test "CS101 Balanced mode initiate_link: :after_remote_reset and set_initiate_link/2" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{use_single_char_ack: true}
    pop_fun = fn st -> {nil, st} end
    callbacks = %{handle_user_data: fn st, _ud -> st end}

    # 1. Slave with initiate_link: :after_remote_reset waits passively before Master sends FC=0
    slave_bll =
      Balanced.new(1, 1, false, ll_params, 5000, initiate_link: :after_remote_reset)

    assert slave_bll.primary_state == :pll_wait_remote_init
    {slave_bll, _app, frames_before, _changes} = Balanced.run(slave_bll, %{}, pop_fun, 1000)
    assert frames_before == []

    # 2. Master sends FC=0 -> Slave replies ACK and transitions to :pll_idle (not :available yet)
    ctrl_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: true}

    {slave_bll, _app, [ack_reply], changes_after_fc0} =
      Balanced.handle_frame(slave_bll, {:fixed_frame, ctrl_fc0, 1}, %{}, callbacks, 1050)

    assert ack_reply == :single_char_ack
    assert changes_after_fc0 == []
    assert slave_bll.primary_state == :pll_idle

    # 3. Slave now initiates its own FC=9 -> FC=0 -> ACK handshake
    {slave_bll, _app, [slave_fc9], _} = Balanced.run(slave_bll, %{}, pop_fun, 1060)
    assert {:fixed_frame, %{fc: 9, dir: false, prm: true}, 1} = slave_fc9

    ctrl_fc11 = %{fc: 11, fcb_or_acd: false, fcv_or_dfc: false, prm: false, dir: true}

    {slave_bll, _app, [slave_fc0], _} =
      Balanced.handle_frame(slave_bll, {:fixed_frame, ctrl_fc11, 1}, %{}, callbacks, 1070)

    assert {:fixed_frame, %{fc: 0, dir: false, prm: true}, 1} = slave_fc0

    {slave_bll, _app, [], changes_after_ack} =
      Balanced.handle_frame(slave_bll, :single_char_ack, %{}, callbacks, 1080)

    assert changes_after_ack == [{-1, :available}]
    assert slave_bll.primary_state == :pll_link_layers_available

    # 4. Runtime set_initiate_link/2 supports switching across all three enum values
    bll_rt = Balanced.new(1, 1, false, ll_params)
    assert bll_rt.initiate_link == false
    assert bll_rt.primary_state == :pll_wait_remote_init

    bll_rt = Balanced.set_initiate_link(bll_rt, true)
    assert bll_rt.initiate_link == true
    assert bll_rt.primary_state == :pll_idle

    bll_rt = Balanced.set_initiate_link(bll_rt, :after_remote_reset)
    assert bll_rt.initiate_link == :after_remote_reset
    assert bll_rt.primary_state == :pll_wait_remote_init

    # 5. End-to-end Master <-> Slave with set_initiate_link(:after_remote_reset)
    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        link_address: 1,
        other_station_address: 1,
        dir: false,
        owner: self(),
        tick_interval_ms: 10
      )

    assert :ok = Slave.set_initiate_link(slave, :after_remote_reset)

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        own_address: 1,
        slave_address: 1,
        dir: true,
        owner: self(),
        tick_interval_ms: 10
      )

    assert :ok = Master.set_initiate_link(master, true)
    assert_receive {:iec60870_cs101_master, ^master, {:link_state, -1, :available}}, 2000
    assert_receive {:iec60870_cs101_slave, ^slave, {:link_state, -1, :available}}, 2000

    Master.stop(master)
    Slave.stop(slave)
  end

  test "CS101 Balanced resets next_fcb to true when sending FC=0 after odd number of FCB toggles" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{use_single_char_ack: true}
    pop_fun = fn st -> {nil, st} end
    callbacks = %{handle_user_data: fn st, _ud -> st end}

    # Simulate a station that previously toggled next_fcb to false (e.g. after 1 confirmed send)
    # and then re-enters link initialization (:pll_idle -> FC=9 -> FC=11 -> FC=0)
    bll = %{Balanced.new(1, 1, true, ll_params) | next_fcb: false, primary_state: :pll_idle}

    # 1. Path A: handle_primary_message receives FC=11 and immediately sends FC=0
    {bll, _app, [frame_fc9], _} = Balanced.run(bll, %{}, pop_fun, 1000)
    assert {:fixed_frame, %{fc: 9}, 1} = frame_fc9

    ctrl_fc11 = %{fc: 11, fcb_or_acd: false, fcv_or_dfc: false, prm: false, dir: false}

    {bll, _app, [frame_fc0], _} =
      Balanced.handle_frame(bll, {:fixed_frame, ctrl_fc11, 1}, %{}, callbacks, 1010)

    assert {:fixed_frame, %{fc: 0}, 1} = frame_fc0
    assert bll.next_fcb == true

    # After ACK, first confirmed frame (FC=3) must carry FCB=true
    {bll, _app, [], _} = Balanced.handle_frame(bll, :single_char_ack, %{}, callbacks, 1020)

    {bll, _app, [first_data_frame], _} =
      Balanced.run(bll, %{}, fn st -> {<<1, 2, 3>>, st} end, 1030)

    assert {:variable_frame, %{fc: 3, fcb_or_acd: true, fcv_or_dfc: true}, 1, <<1, 2, 3>>} =
             first_data_frame

    assert bll.next_fcb == false

    # 2. Path B: run/4 in :pll_execute_request_status_of_link with waiting_for_response: false sends FC=0
    bll_path_b = %{
      Balanced.new(1, 1, true, ll_params)
      | next_fcb: false,
        waiting_for_response: false,
        primary_state: :pll_execute_request_status_of_link
    }

    {bll_path_b, _app, [frame_fc0_b], _} = Balanced.run(bll_path_b, %{}, pop_fun, 2000)
    assert {:fixed_frame, %{fc: 0}, 1} = frame_fc0_b
    assert bll_path_b.next_fcb == true
  end

  test "CS101 Balanced Master require_bidirectional_reset: waits for remote FC=0, gates business frames, and times out via timeout_link_state" do
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{use_single_char_ack: true, timeout_link_state: 500}
    callbacks = %{handle_user_data: fn st, _ud -> st end}

    pop_with_data = fn
      [h | t] -> {h, t}
      [] -> {nil, []}
    end

    # 1. With require_bidirectional_reset: true, Master completes its own FC=9 -> FC=0 -> ACK
    master_bll =
      Balanced.new(1, 1, true, ll_params, 5000, require_bidirectional_reset: true)

    {master_bll, queue, [fc9], _} = Balanced.run(master_bll, [<<1, 2, 3>>], pop_with_data, 1000)
    assert {:fixed_frame, %{fc: 9, dir: true, prm: true}, 1} = fc9

    ctrl_fc11 = %{fc: 11, fcb_or_acd: false, fcv_or_dfc: false, prm: false, dir: false}

    {master_bll, queue, [fc0], _} =
      Balanced.handle_frame(master_bll, {:fixed_frame, ctrl_fc11, 1}, queue, callbacks, 1010)

    assert {:fixed_frame, %{fc: 0, dir: true, prm: true}, 1} = fc0

    # Slave ACKs Master's FC=0 -> Master MUST NOT report :available yet; enters :pll_wait_remote_reset
    {master_bll, queue, [], ack_changes} =
      Balanced.handle_frame(master_bll, :single_char_ack, queue, callbacks, 1020)

    assert ack_changes == []
    assert master_bll.primary_state == :pll_wait_remote_reset
    assert master_bll.state != :available

    # During wait interval: queued business frame MUST NOT be sent
    {master_bll, queue, wait_frames, wait_changes} =
      Balanced.run(master_bll, queue, pop_with_data, 1200)

    assert wait_frames == []
    assert wait_changes == []
    assert queue == [<<1, 2, 3>>]

    # Link management frames from Slave (FC=9) are still answered while waiting
    ctrl_slave_fc9 = %{fc: 9, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

    {master_bll, queue, [reply_fc11], _} =
      Balanced.handle_frame(master_bll, {:fixed_frame, ctrl_slave_fc9, 1}, queue, callbacks, 1250)

    assert {:fixed_frame, %{fc: 11, dir: true, prm: false}, 1} = reply_fc11

    # Slave sends FC=0 -> Master ACKs, reports :available (:bidirectional_reset_confirmed), then sends queued business frame
    ctrl_slave_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

    {master_bll, queue, [ack_to_slave], avail_changes} =
      Balanced.handle_frame(master_bll, {:fixed_frame, ctrl_slave_fc0, 1}, queue, callbacks, 1300)

    assert ack_to_slave == :single_char_ack
    assert avail_changes == [{-1, :available}]
    assert master_bll.primary_state == :pll_link_layers_available
    assert master_bll.last_change_reason == :bidirectional_reset_confirmed

    # Next run tick pops and sends the first business frame
    {_master_bll, queue_after, [data_frame], _} =
      Balanced.run(master_bll, queue, pop_with_data, 1310)

    assert {:variable_frame, %{fc: 3, dir: true, prm: true, fcb_or_acd: true}, 1, <<1, 2, 3>>} =
             data_frame

    assert queue_after == []

    # 2. If Slave never sends FC=0, waiting times out after ll_params.timeout_link_state (500ms)
    #    with reason: :remote_reset_timeout and resets both directions for re-init
    timeout_bll =
      Balanced.new(1, 1, true, ll_params, 5000, require_bidirectional_reset: true)

    {timeout_bll, _, [_], _} = Balanced.run(timeout_bll, [], pop_with_data, 2000)

    {timeout_bll, _, [_], _} =
      Balanced.handle_frame(timeout_bll, {:fixed_frame, ctrl_fc11, 1}, [], callbacks, 2010)

    {timeout_bll, _, [], []} =
      Balanced.handle_frame(timeout_bll, :single_char_ack, [], callbacks, 2020)

    assert timeout_bll.primary_state == :pll_wait_remote_reset

    # Exceed timeout_link_state (2020 + 501 = 2521)
    {timeout_bll, _, [], timeout_changes} = Balanced.run(timeout_bll, [], pop_with_data, 2521)
    assert timeout_changes == [{-1, :error}]
    assert timeout_bll.last_change_reason == :remote_reset_timeout
    assert timeout_bll.primary_state == :pll_idle
    assert timeout_bll.remote_reset_received == false

    # 3. Default (require_bidirectional_reset: false) becomes :available immediately on ACK
    default_bll = Balanced.new(1, 1, true, ll_params, 5000)
    {default_bll, _, [_], _} = Balanced.run(default_bll, [], pop_with_data, 3000)

    {default_bll, _, [_], _} =
      Balanced.handle_frame(default_bll, {:fixed_frame, ctrl_fc11, 1}, [], callbacks, 3010)

    {default_bll, _, [], default_changes} =
      Balanced.handle_frame(default_bll, :single_char_ack, [], callbacks, 3020)

    assert default_changes == [{-1, :available}]
    assert default_bll.primary_state == :pll_link_layers_available
  end

  test "CS101 Balanced Master require_bidirectional_reset: true interoperates end-to-end with Slave initiate_link: :after_remote_reset" do
    alias IEC60870.LinkLayerParameters

    {:ok, bus} = VirtualBus.start_link()

    {:ok, slave} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        link_address: 1,
        other_station_address: 1,
        dir: false,
        initiate_link: :after_remote_reset,
        owner: self(),
        tick_interval_ms: 10
      )

    {:ok, master} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        own_address: 1,
        slave_address: 1,
        dir: true,
        require_bidirectional_reset: true,
        ll_params: %LinkLayerParameters{timeout_link_state: 2000},
        owner: self(),
        tick_interval_ms: 10
      )

    assert_receive {:iec60870_cs101_master, ^master, {:link_state, -1, :available}}, 2000
    assert_receive {:iec60870_cs101_slave, ^slave, {:link_state, -1, :available}}, 2000

    Master.stop(master)
    Slave.stop(slave)
  end

  test "CS101 Balanced FC=11, fixed-frame ACK, and FC=15 use other_station_address for 1-byte and 2-byte link addresses" do
    alias IEC60870.CS101.LinkLayer.{Balanced, SecondaryUnbalanced}
    alias IEC60870.LinkLayerParameters

    callbacks = %{handle_user_data: fn st, _ud -> st end}

    for addr_len <- [1, 2] do
      ll_params_fixed_ack = %LinkLayerParameters{
        address_length: addr_len,
        use_single_char_ack: false
      }

      # Master own_address = 0, other_station_address = 1
      master_bll = Balanced.new(0, 1, true, ll_params_fixed_ack)
      # Slave link_address = 1, other_station_address = 0
      slave_bll = Balanced.new(1, 0, false, ll_params_fixed_ack)

      # 1. Master receives FC=9 from Slave -> replies FC=11 addressed to Slave (1)
      ctrl_slave_fc9 = %{fc: 9, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

      {_, _, [master_fc11], _} =
        Balanced.handle_frame(
          master_bll,
          {:fixed_frame, ctrl_slave_fc9, 0},
          %{},
          callbacks,
          1000
        )

      assert {:fixed_frame, %{fc: 11, dir: true, prm: false}, 1} = master_fc11
      assert {:ok, master_fc11_bin} = Frame.encode(master_fc11, addr_len)

      if addr_len == 2 do
        assert master_fc11_bin == <<0x10, 0x8B, 0x01, 0x00, 0x8C, 0x16>>
      end

      assert {:ok, ^master_fc11} = Frame.decode(master_fc11_bin, addr_len)

      # 2. Slave receives FC=9 from Master -> replies FC=11 addressed to Master (0)
      ctrl_master_fc9 = %{fc: 9, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: true}

      {_, _, [slave_fc11], _} =
        Balanced.handle_frame(
          slave_bll,
          {:fixed_frame, ctrl_master_fc9, 1},
          %{},
          callbacks,
          1010
        )

      assert {:fixed_frame, %{fc: 11, dir: false, prm: false}, 0} = slave_fc11
      assert {:ok, slave_fc11_bin} = Frame.encode(slave_fc11, addr_len)
      assert {:ok, ^slave_fc11} = Frame.decode(slave_fc11_bin, addr_len)

      # 3. With single-char ACK disabled, FC=0 reset replies fixed-frame ACK addressed to peer
      ctrl_slave_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

      {_, _, [master_ack], _} =
        Balanced.handle_frame(
          master_bll,
          {:fixed_frame, ctrl_slave_fc0, 0},
          %{},
          callbacks,
          1020
        )

      assert {:fixed_frame, %{fc: 0, dir: true, prm: false}, 1} = master_ack
      assert {:ok, master_ack_bin} = Frame.encode(master_ack, addr_len)
      assert {:ok, ^master_ack} = Frame.decode(master_ack_bin, addr_len)

      ctrl_master_fc0 = %{fc: 0, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: true}

      {_, _, [slave_ack], _} =
        Balanced.handle_frame(
          slave_bll,
          {:fixed_frame, ctrl_master_fc0, 1},
          %{},
          callbacks,
          1030
        )

      assert {:fixed_frame, %{fc: 0, dir: false, prm: false}, 0} = slave_ack
      assert {:ok, slave_ack_bin} = Frame.encode(slave_ack, addr_len)
      assert {:ok, ^slave_ack} = Frame.decode(slave_ack_bin, addr_len)

      # 4. Unsupported FC -> FC=15 also uses other_station_address
      ctrl_unsupported = %{fc: 7, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false}

      {_, _, [master_fc15], _} =
        Balanced.handle_frame(
          master_bll,
          {:fixed_frame, ctrl_unsupported, 0},
          %{},
          callbacks,
          1040
        )

      assert {:fixed_frame, %{fc: 15, dir: true, prm: false}, 1} = master_fc15

      # 5. With single-char ACK enabled, still sends :single_char_ack (0xE5)
      ll_params_e5 = %LinkLayerParameters{address_length: addr_len, use_single_char_ack: true}
      master_e5 = Balanced.new(0, 1, true, ll_params_e5)

      {_, _, [:single_char_ack], _} =
        Balanced.handle_frame(
          master_e5,
          {:fixed_frame, ctrl_slave_fc0, 0},
          %{},
          callbacks,
          1050
        )

      # 6. Unbalanced secondary keeps replying with its own link address
      unbal_sll = SecondaryUnbalanced.new(5, ll_params_fixed_ack)

      unbal_cbs = %{
        is_class_1_available: fn _ -> false end,
        pop_class_1_data: fn st -> {nil, st} end,
        pop_class_2_data: fn st -> {nil, st} end,
        handle_user_data: fn st, _ud, _bcast -> st end,
        reset_cu_received: fn st, _only_fcb -> st end
      }

      {_, _, [unbal_fc11], _} =
        SecondaryUnbalanced.handle_frame(
          unbal_sll,
          {:fixed_frame, %{fc: 9, fcb_or_acd: false, fcv_or_dfc: false, prm: true, dir: false},
           5},
          %{},
          unbal_cbs,
          1060
        )

      assert {:fixed_frame, %{fc: 11, prm: false}, 5} = unbal_fc11
    end
  end

  test "CS101 Balanced Master and Slave default to same-address link unless explicitly overridden" do
    {:ok, bus} = VirtualBus.start_link()

    # Slave with only link_address: 7 -> other_station_address defaults to 7
    {:ok, slave_same} =
      Slave.start_link(transport: {VirtualBus, bus}, mode: :balanced, link_address: 7, dir: false)

    s_same_state = :sys.get_state(slave_same)
    assert s_same_state.link_layer.address == 7
    assert s_same_state.link_layer.other_station_address == 7
    Slave.stop(slave_same)

    # Slave with explicit other_station_address: 0 -> respects explicit 0
    {:ok, slave_diff} =
      Slave.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        link_address: 7,
        other_station_address: 0,
        dir: false
      )

    s_diff_state = :sys.get_state(slave_diff)
    assert s_diff_state.link_layer.address == 7
    assert s_diff_state.link_layer.other_station_address == 0
    Slave.stop(slave_diff)

    # Master with only slave_address: 7 -> own_address defaults to 7
    {:ok, master_same} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        slave_address: 7,
        dir: true
      )

    m_same_state = :sys.get_state(master_same)
    assert m_same_state.link_layer.address == 7
    assert m_same_state.link_layer.other_station_address == 7
    Master.stop(master_same)

    # Master with explicit own_address: 0 -> respects explicit 0
    {:ok, master_diff} =
      Master.start_link(
        transport: {VirtualBus, bus},
        mode: :balanced,
        own_address: 0,
        slave_address: 7,
        dir: true
      )

    m_diff_state = :sys.get_state(master_diff)
    assert m_diff_state.link_layer.address == 0
    assert m_diff_state.link_layer.other_station_address == 7
    Master.stop(master_diff)
  end

  test "Frame.extract_stream/2 resynchronizes byte-by-byte without swallowing overlapping or trailing frames" do
    alias IEC60870.CS101.Frame

    ctrl = %{dir: false, prm: true, fcb_or_acd: false, fcv_or_dfc: false, fc: 9}
    {:ok, good} = Frame.encode({:fixed_frame, ctrl, 1}, 2)
    {:ok, good_decoded} = Frame.decode(good, 2)

    # Leading noise
    assert {[^good_decoded], [{:sync_error, 0xFF}], <<>>} =
             Frame.extract_stream(<<0xFF>> <> good, 2)

    # Corrupted fixed frame (bad checksum) + valid frame
    {head, <<cs, 0x16>>} = :erlang.split_binary(good, byte_size(good) - 2)
    bad = head <> <<Bitwise.bxor(cs, 1), 0x16>>
    {frames, errors, rest} = Frame.extract_stream(bad <> good, 2)
    assert frames == [good_decoded]
    assert errors != []
    assert rest == <<>>

    # Overlapping 0x10 start byte before valid frame
    {frames, errors, rest} = Frame.extract_stream(<<0x10, 0x00>> <> good, 2)
    assert frames == [good_decoded]
    assert errors != []
    assert rest == <<>>

    # Mid-noise between two valid frames
    {frames, errors, rest} = Frame.extract_stream(good <> <<0xFF>> <> good, 2)
    assert frames == [good_decoded, good_decoded]
    assert errors == [{:sync_error, 0xFF}]
    assert rest == <<>>

    # Invalid variable frame header before valid frame
    {frames, errors, rest} = Frame.extract_stream(<<0x68, 3, 4, 0x68>> <> good, 2)
    assert frames == [good_decoded]
    assert errors != []
    assert rest == <<>>

    # Valid incomplete variable frame containing embedded ACK and 0xE5 must stay buffered
    ack = Base.decode16!("100001000116")
    payload = <<9, 2, 3, 0, 1, 0>> <> ack <> <<0xE5, 0, 0, 0x10, 0x68, 0>>
    var_ctrl = %{dir: false, prm: true, fcb_or_acd: true, fcv_or_dfc: true, fc: 3}
    {:ok, full_var} = Frame.encode({:variable_frame, var_ctrl, 1, payload}, 2)
    partial = binary_part(full_var, 0, byte_size(full_var) - 1)
    assert {[], [], ^partial} = Frame.extract_stream(partial, 2)
  end

  test "Frame.recover_stale_buffer/3 recovers masked frames and respects single-char ACK policy" do
    alias IEC60870.CS101.Frame

    ack = Base.decode16!("100001000116")
    {:ok, ack_decoded} = Frame.decode(ack, 2)
    stale = Base.decode16!("68505068")

    # Recovers fixed ACK hidden behind stale 0x68 header
    {frames, errors, rest} = Frame.recover_stale_buffer(stale <> ack, 2, false)
    assert frames == [ack_decoded]
    assert errors != []
    assert rest == <<>>

    # When single-char ACK is disabled, bare 0xE5 inside stale buffer is not promoted to ACK
    {frames_e5, errors_e5, rest_e5} = Frame.recover_stale_buffer(stale <> <<0xE5>>, 2, false)
    assert frames_e5 == []
    assert errors_e5 != []
    assert rest_e5 == <<>>
  end

  test "Balanced.handle_frame/5 rejects wrong address and wrong direction without mutating state" do
    alias IEC60870.CS101.Frame
    alias IEC60870.CS101.LinkLayer.Balanced
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{
      address_length: 2,
      use_single_char_ack: false,
      timeout_for_ack: 1000,
      timeout_repeat: 3000
    }

    bll = %{
      Balanced.new(1, 1, true, ll_params)
      | state: :available,
        primary_state: :pll_link_layers_available,
        last_received_msg: 500
    }

    pop = fn
      [h | t] -> {h, t}
      [] -> {nil, []}
    end

    {waiting, _q, [_sent], _} = Balanced.run(bll, [<<1, 2, 3>>], pop, 1000)
    assert waiting.waiting_for_response == true
    assert waiting.last_sent_asdu_bin == <<1, 2, 3>>

    # Wrong link address (addr 2 instead of 1)
    {:ok, wrong_addr_ack} = Frame.decode(Base.decode16!("100002000216"), 2)
    {after_wrong_addr, _, [], []} = Balanced.handle_frame(waiting, wrong_addr_ack, [], %{}, 1100)
    assert after_wrong_addr.waiting_for_response == true
    assert after_wrong_addr.last_sent_asdu_bin == <<1, 2, 3>>
    assert after_wrong_addr.last_received_msg == 500

    # Wrong direction (DIR=1 same as local Master)
    {:ok, wrong_dir_ack} = Frame.decode(Base.decode16!("108001008116"), 2)
    {after_wrong_dir, _, [], []} = Balanced.handle_frame(waiting, wrong_dir_ack, [], %{}, 1150)
    assert after_wrong_dir.waiting_for_response == true
    assert after_wrong_dir.last_sent_asdu_bin == <<1, 2, 3>>
    assert after_wrong_dir.last_received_msg == 500

    # Valid ACK (addr 1, DIR=0)
    {:ok, valid_ack} = Frame.decode(Base.decode16!("100001000116"), 2)
    {after_valid, _, [], []} = Balanced.handle_frame(waiting, valid_ack, [], %{}, 1200)
    assert after_valid.waiting_for_response == false
    assert after_valid.last_sent_asdu_bin == nil
    assert after_valid.last_received_msg == 1200
  end

  test "Unbalanced mode ignores late responses when idle, ignores bus 0xE5/PRM=0 echo, and supports address_length: 0" do
    alias IEC60870.CS101.Frame
    alias IEC60870.CS101.LinkLayer.{PrimaryUnbalanced, SecondaryUnbalanced}
    alias IEC60870.LinkLayerParameters

    ll_params = %LinkLayerParameters{address_length: 2, use_single_char_ack: false}

    # 1. PrimaryUnbalanced: late FC=8 / FC=9 / FC=11 when not waiting_for_response must not drop link to :error
    pll = PrimaryUnbalanced.new(ll_params) |> PrimaryUnbalanced.add_slave(1)
    sc = %{pll.slaves[1] | state: :available, primary_state: :pll_link_layers_available}
    pll = %{pll | slaves: %{1 => sc}}

    late_fc8 = {:variable_frame, Frame.decode_control(8), 1, <<1, 2, 3>>}
    {pll_after, events, changes} = PrimaryUnbalanced.handle_frame(pll, late_fc8, 3430)
    assert pll_after.slaves[1].state == :available
    assert pll_after.slaves[1].primary_state == :pll_link_layers_available
    assert events == []
    assert changes == []

    # 2. SecondaryUnbalanced: 0xE5 and PRM=0 frames (other slaves / RS-485 echo) must be ignored without :error
    sll = %{SecondaryUnbalanced.new(1, ll_params) | state: :available, last_received_msg: 100}

    callbacks = %{
      is_class_1_available: fn _ -> false end,
      pop_class_1_data: fn st -> {nil, st} end,
      pop_class_2_data: fn st -> {nil, st} end,
      handle_user_data: fn st, _bin, _bcast -> st end,
      reset_cu_received: fn st, _only_fcb -> st end
    }

    {sll_e5, _, [], []} =
      SecondaryUnbalanced.handle_frame(sll, :single_char_ack, %{}, callbacks, 200)

    assert sll_e5.state == :available
    assert sll_e5.last_received_msg == 100

    echo_reply =
      {:fixed_frame, %{dir: false, prm: false, fcb_or_acd: false, fcv_or_dfc: false, fc: 0}, 1}

    {sll_echo, _, [], []} = SecondaryUnbalanced.handle_frame(sll, echo_reply, %{}, callbacks, 250)
    assert sll_echo.state == :available
    assert sll_echo.last_received_msg == 100

    # 3. SecondaryUnbalanced with address_length: 0 accepts frames with decoded addr 0 even if link_address is 1
    ll_params_0 = %LinkLayerParameters{address_length: 0, use_single_char_ack: false}
    sll0 = SecondaryUnbalanced.new(1, ll_params_0)

    req_status =
      {:fixed_frame, %{dir: false, prm: true, fcb_or_acd: false, fcv_or_dfc: false, fc: 9}, 0}

    {sll0_after, _, replies, _changes} =
      SecondaryUnbalanced.handle_frame(sll0, req_status, %{}, callbacks, 300)

    assert sll0_after.state == :available
    assert [{:fixed_frame, %{prm: false, fc: 11}, 1}] = replies
  end

  test "CS101 Master recovers masked ACK before retransmit while preserving split variable frames with embedded ACK" do
    alias IEC60870.CS101.{Frame, Master}
    alias IEC60870.LinkLayerParameters

    defmodule FastLoopback101 do
      @behaviour IEC60870.CS101.Transport
      def send_data(owner, bytes) do
        send(owner, {:fast_tx, self(), bytes})
        :ok
      end

      def close(_), do: :ok
    end

    ll = %LinkLayerParameters{
      address_length: 2,
      use_single_char_ack: false,
      timeout_for_ack: 120,
      timeout_repeat: 400,
      timeout_link_state: 1000
    }

    ack = Base.decode16!("100001000116")
    stale = Base.decode16!("68505068")

    # 1. Masked ACK behind stale 0x68 header is recovered before retransmission
    {:ok, master} =
      Master.start_link(
        transport: {FastLoopback101, self()},
        mode: :balanced,
        ll_params: ll,
        tick_interval_ms: 10
      )

    on_exit(fn -> if Process.alive?(master), do: Master.stop(master) end)

    assert_receive {:fast_tx, ^master, _fc9}, 500
    send(master, {:circuits_uart, "memory", Base.decode16!("100B01000C16")})
    assert_receive {:fast_tx, ^master, _fc0}, 500
    send(master, {:circuits_uart, "memory", ack})
    _ = :sys.get_state(master)

    assert :ok = Master.send_interrogation_command(master, :activation, 1, 20)
    assert_receive {:fast_tx, ^master, orig_ic}, 500

    # Deliver stale 0x68 header + valid ACK right after sending command
    send(master, {:circuits_uart, "memory", stale <> ack})
    Process.sleep(180)

    state = :sys.get_state(master)
    assert state.link_layer.primary_state == :pll_link_layers_available
    assert state.recv_buffer == <<>>
    refute_received {:fast_tx, ^master, ^orig_ic}

    # 2. Split valid variable frame containing embedded ACK and 0xE5 must not leak inner frames
    payload = <<9, 2, 3, 0, 1, 0>> <> ack <> <<0xE5, 0, 0, 0x10, 0x68, 0>>
    var_ctrl = %{dir: false, prm: true, fcb_or_acd: true, fcv_or_dfc: true, fc: 3}
    {:ok, full_var} = Frame.encode({:variable_frame, var_ctrl, 1, payload}, 2)
    {part1, part2} = :erlang.split_binary(full_var, byte_size(full_var) - 3)

    send(master, {:circuits_uart, "memory", part1})
    mid_state = :sys.get_state(master)
    assert mid_state.recv_buffer == part1
    refute_received {:fast_tx, ^master, _}

    send(master, {:circuits_uart, "memory", part2})
    end_state = :sys.get_state(master)
    assert end_state.recv_buffer == <<>>
    assert_receive {:fast_tx, ^master, reply_ack}, 500
    assert reply_ack == Base.decode16!("108001008116")
  end
end
