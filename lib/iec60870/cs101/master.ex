defmodule IEC60870.CS101.Master do
  @moduledoc """
  IEC 60870-5-101 Master (`cs101_master.c`), supporting both `:balanced` and `:unbalanced` link layer modes.

  Features:
  - Multi-slave polling and addressing in `:unbalanced` mode (`add_slave/2`, `use_slave_address/2`, `poll_single_slave/2`, `request_class_1_data/2`, `request_class_2_data/2`)
  - Automatic Class 1 polling when `ACD` (Access Demand) bit is set by a slave
  - Full-duplex peer-to-peer transmission in `:balanced` mode (`DIR = true` by default)
  - Convenience command functions (`send_interrogation_command/4`, `send_clock_sync_command/3`, `send_process_command/4`, `send_asdu/2`, etc.)
  """

  use GenServer

  alias IEC60870.{AppLayerParameters, ASDU, InformationObject, LinkLayerParameters}
  alias IEC60870.CS101.{Frame, Queue, Transport}
  alias IEC60870.CS101.LinkLayer.{Balanced, PrimaryUnbalanced}
  alias IEC60870.IO.System, as: SystemIO
  alias IEC60870.Telemetry
  alias IEC60870.Types.CPTime.CP56Time2a

  @type mode :: :balanced | :unbalanced

  defstruct [
    :transport,
    :tty,
    :mode,
    :ll_params,
    :al_params,
    :link_layer,
    :user_data_queue,
    :owner,
    :asdu_handler,
    :link_state_handler,
    :raw_message_handler,
    :tick_ref,
    :auto_poll_ref,
    :reopen_ref,
    uart_opts: [],
    managed_transport?: false,
    uart_error_policy: :notify,
    uart_reopen_ms: 1_000,
    auto_poll_ms: nil,
    own_address: 0,
    slave_address: 1,
    dir: true,
    recv_buffer: <<>>,
    recv_buffer_updated_at: nil,
    link_states: %{},
    tick_interval_ms: 20
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  @doc """
  Starts a `CS101.Master` GenServer.

  Options:
  - `:transport` (required) - `{transport_mod, handle}` (e.g. `VirtualBus.attach(bus)`)
  - `:mode` - `:unbalanced` or `:balanced` (default `:unbalanced`)
  - `:ll_params` - `%IEC60870.LinkLayerParameters{}`
  - `:al_params` - `%IEC60870.AppLayerParameters{}`
  - `:own_address` - own link layer address for balanced mode (defaults to `:slave_address`)
  - `:slave_address` - default target slave link address (default `1`)
  - `:slaves` - list of slave link addresses to register initially in unbalanced mode
  - `:dir` - `DIR` bit in balanced mode (default `true`)
  - `:initiate_link` - link initialization mode in balanced mode: `true`, `false`, or `:after_remote_reset` (default `dir`)
  - `:auto_link_test` - whether to send periodic `FC=2` link test on idle timeout in balanced mode (default `dir`)
  - `:require_bidirectional_reset` - when `true` in balanced mode, waits for both local `FC=0` ACK and remote `FC=0` before becoming `:available` (default `false`; uses `ll_params.timeout_link_state` as wait timeout)
  - `:queue_size` - max ASDU queue size in balanced mode (default `100`)
  - `:owner` - PID to receive `{:iec60870_cs101_master, master_pid, event}` messages
  - `:asdu_handler` - `fn master_pid, slave_addr, asdu -> any() end`
  - `:link_state_handler` - `fn master_pid, slave_addr, new_state -> any() end`
  - `:raw_message_handler` - `fn master_pid, bytes, sent? -> any() end`
  """
  def start_link(opts) do
    {gen_opts, init_opts} = Keyword.split(opts, [:name, :timeout, :debug, :spawn_opt])
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @spec add_slave(GenServer.server(), non_neg_integer()) :: :ok
  def add_slave(master, slave_address) do
    GenServer.call(master, {:add_slave, slave_address})
  end

  @spec use_slave_address(GenServer.server(), non_neg_integer()) :: :ok
  def use_slave_address(master, slave_address) do
    GenServer.call(master, {:use_slave_address, slave_address})
  end

  @spec poll_single_slave(GenServer.server(), non_neg_integer()) :: :ok
  def poll_single_slave(master, slave_address) do
    GenServer.call(master, {:request_class_2, slave_address})
  end

  @spec request_class_1_data(GenServer.server(), non_neg_integer()) :: :ok
  def request_class_1_data(master, slave_address) do
    GenServer.call(master, {:request_class_1, slave_address})
  end

  @spec request_class_2_data(GenServer.server(), non_neg_integer()) :: :ok
  def request_class_2_data(master, slave_address) do
    GenServer.call(master, {:request_class_2, slave_address})
  end

  @spec is_channel_ready?(GenServer.server(), non_neg_integer()) :: boolean()
  def is_channel_ready?(master, slave_address) do
    GenServer.call(master, {:is_channel_ready, slave_address})
  end

  @spec send_link_layer_test_function(GenServer.server(), non_neg_integer() | nil) :: :ok
  def send_link_layer_test_function(master, slave_address \\ nil) do
    GenServer.call(master, {:send_link_test, slave_address})
  end

  @spec send_asdu(GenServer.server(), ASDU.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  def send_asdu(master, %ASDU{} = asdu, slave_address \\ nil) do
    GenServer.call(master, {:send_asdu, asdu, slave_address})
  end

  def send_interrogation_command(master, cot \\ :activation, ca, qoi \\ 20, slave_address \\ nil) do
    io = SystemIO.interrogation_command(0, qoi)
    send_process_command(master, cot, ca, io, slave_address)
  end

  def send_counter_interrogation_command(
        master,
        cot \\ :activation,
        ca,
        qcc \\ 5,
        slave_address \\ nil
      ) do
    io = SystemIO.counter_interrogation_command(0, qcc)
    send_process_command(master, cot, ca, io, slave_address)
  end

  def send_read_command(master, ca, ioa, slave_address \\ nil) do
    io = SystemIO.read_command(ioa)
    send_process_command(master, :request, ca, io, slave_address)
  end

  def send_clock_sync_command(master, ca, %CP56Time2a{} = new_time, slave_address \\ nil) do
    io = SystemIO.clock_sync_command(0, new_time)
    send_process_command(master, :activation, ca, io, slave_address)
  end

  def send_test_command(master, ca, slave_address \\ nil) do
    io = SystemIO.test_command(0)
    send_process_command(master, :activation, ca, io, slave_address)
  end

  def send_process_command(master, cot, ca, io, slave_address \\ nil) when is_struct(io) do
    GenServer.call(master, {:send_process_command, cot, ca, io, slave_address})
  end

  @doc """
  Sets the DIR bit in balanced link layer mode.
  """
  @spec set_dir(GenServer.server(), boolean()) :: :ok
  def set_dir(master, dir) when is_boolean(dir), do: GenServer.call(master, {:set_dir, dir})

  @doc """
  Sets link initialization mode (`true`, `false`, or `:after_remote_reset`) in balanced link layer mode.
  """
  @spec set_initiate_link(GenServer.server(), boolean() | :after_remote_reset) :: :ok
  def set_initiate_link(master, mode) when mode in [true, false, :after_remote_reset],
    do: GenServer.call(master, {:set_initiate_link, mode})

  @doc """
  Sets own link layer address in balanced mode.
  """
  @spec set_own_address(GenServer.server(), non_neg_integer()) :: :ok
  def set_own_address(master, address) when is_integer(address) and address >= 0,
    do: GenServer.call(master, {:set_own_address, address})

  @doc """
  Sets idle timeout in milliseconds.
  """
  @spec set_idle_timeout(GenServer.server(), pos_integer()) :: :ok
  def set_idle_timeout(master, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: GenServer.call(master, {:set_idle_timeout, timeout_ms})

  @spec get_app_layer_parameters(GenServer.server()) :: AppLayerParameters.t()
  def get_app_layer_parameters(master), do: GenServer.call(master, :get_al_params)

  @spec get_link_layer_parameters(GenServer.server()) :: LinkLayerParameters.t()
  def get_link_layer_parameters(master), do: GenServer.call(master, :get_ll_params)

  @spec start(GenServer.server()) :: :ok
  def start(_master), do: :ok

  @spec stop(GenServer.server()) :: :ok
  def stop(master), do: GenServer.stop(master, :normal)

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    Telemetry.put_context(Keyword.get(opts, :telemetry_context))

    mode = Keyword.get(opts, :mode, :unbalanced)
    ll_params = Keyword.get(opts, :ll_params, %LinkLayerParameters{})
    al_params = Keyword.get(opts, :al_params, %AppLayerParameters{max_size_of_asdu: 249})
    slave_address = Keyword.get(opts, :slave_address, 1)
    own_address = Keyword.get(opts, :own_address, slave_address)
    dir = Keyword.get(opts, :dir, true)
    queue_size = Keyword.get(opts, :queue_size, 100)
    idle_timeout = Keyword.get(opts, :idle_timeout, ll_params.timeout_link_state)
    tick_interval = Keyword.get(opts, :tick_interval_ms, 20)
    auto_poll_ms = Keyword.get(opts, :auto_poll_ms)
    uart_opts = Keyword.get(opts, :uart_opts, [])
    uart_error_policy = Keyword.get(opts, :uart_error_policy, :notify)
    uart_reopen_ms = Keyword.get(opts, :uart_reopen_ms, 1_000)

    case init_transport(opts, uart_opts, :master) do
      {:ok, transport, managed?, tty} ->
        transport_mod = elem(transport, 0)

        Telemetry.execute(
          [:iec60870, :cs101, :transport],
          %{system_time: System.system_time()},
          %{
            protocol: :cs101,
            role: :master,
            pid: self(),
            transport: transport_mod,
            stage: :attach,
            result: :ok,
            reason: nil
          }
        )

        link_layer =
          case mode do
            :unbalanced ->
              pll = PrimaryUnbalanced.new(ll_params)
              initial_slaves = Keyword.get(opts, :slaves, [])

              Enum.reduce(initial_slaves, pll, fn addr, acc ->
                PrimaryUnbalanced.add_slave(acc, addr)
              end)

            :balanced ->
              balanced_opts =
                Keyword.take(opts, [:initiate_link, :auto_link_test, :require_bidirectional_reset])

              Balanced.new(
                own_address,
                slave_address,
                dir,
                ll_params,
                idle_timeout,
                balanced_opts
              )
          end

        tick_ref = Process.send_after(self(), :tick, tick_interval)

        auto_poll_ref =
          if mode == :unbalanced and is_integer(auto_poll_ms) and auto_poll_ms > 0 do
            Process.send_after(self(), :auto_poll, auto_poll_ms)
          else
            nil
          end

        state = %__MODULE__{
          transport: transport,
          tty: tty,
          uart_opts: uart_opts,
          managed_transport?: managed?,
          uart_error_policy: uart_error_policy,
          uart_reopen_ms: uart_reopen_ms,
          mode: mode,
          ll_params: ll_params,
          al_params: al_params,
          link_layer: link_layer,
          user_data_queue: Queue.new(queue_size),
          own_address: own_address,
          slave_address: slave_address,
          dir: dir,
          owner: Keyword.get(opts, :owner),
          asdu_handler: Keyword.get(opts, :asdu_handler),
          link_state_handler: Keyword.get(opts, :link_state_handler),
          raw_message_handler: Keyword.get(opts, :raw_message_handler),
          tick_interval_ms: tick_interval,
          tick_ref: tick_ref,
          auto_poll_ms: auto_poll_ms,
          auto_poll_ref: auto_poll_ref
        }

        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp init_transport(opts, uart_opts, role) do
    cond do
      Keyword.has_key?(opts, :transport) ->
        transport =
          case Keyword.fetch!(opts, :transport) do
            {IEC60870.CS101.Transport.VirtualBus, bus_pid} ->
              IEC60870.CS101.Transport.VirtualBus.attach(bus_pid, self())

            other ->
              other
          end

        {:ok, transport, false, nil}

      is_binary(Keyword.get(opts, :tty)) ->
        tty = Keyword.fetch!(opts, :tty)

        case Transport.UART.open(tty, Keyword.put(uart_opts, :role, role)) do
          {:ok, transport} -> {:ok, transport, true, tty}
          {:error, reason} -> {:error, reason}
        end

      true ->
        # Preserves KeyError when neither :transport nor :tty is provided
        _ = Keyword.fetch!(opts, :transport)
    end
  end

  @impl true
  def handle_call({:add_slave, addr}, _from, %{mode: :unbalanced} = state) do
    pll = PrimaryUnbalanced.add_slave(state.link_layer, addr)
    state = step_link_layer(%{state | link_layer: pll})
    {:reply, :ok, state}
  end

  def handle_call({:add_slave, _addr}, _from, state), do: {:reply, :ok, state}

  def handle_call({:use_slave_address, addr}, _from, state) do
    ll =
      case state.mode do
        :balanced -> %{state.link_layer | other_station_address: addr}
        :unbalanced -> PrimaryUnbalanced.add_slave(state.link_layer, addr)
      end

    {:reply, :ok, %{state | slave_address: addr, link_layer: ll}}
  end

  def handle_call({:request_class_1, addr}, _from, %{mode: :unbalanced} = state) do
    pll =
      state.link_layer
      |> PrimaryUnbalanced.add_slave(addr)
      |> PrimaryUnbalanced.request_class_1(addr)

    state = step_link_layer(%{state | link_layer: pll})
    {:reply, :ok, state}
  end

  def handle_call({:request_class_1, _addr}, _from, state), do: {:reply, :ok, state}

  def handle_call({:request_class_2, addr}, _from, %{mode: :unbalanced} = state) do
    pll =
      state.link_layer
      |> PrimaryUnbalanced.add_slave(addr)
      |> PrimaryUnbalanced.request_class_2(addr)

    state = step_link_layer(%{state | link_layer: pll})
    {:reply, :ok, state}
  end

  def handle_call({:request_class_2, _addr}, _from, state), do: {:reply, :ok, state}

  def handle_call({:is_channel_ready, addr}, _from, %{mode: :unbalanced} = state) do
    {:reply, PrimaryUnbalanced.is_channel_available?(state.link_layer, addr), state}
  end

  def handle_call({:is_channel_ready, _addr}, _from, state) do
    {:reply, not Queue.full?(state.user_data_queue), state}
  end

  def handle_call({:send_link_test, target_addr}, _from, %{mode: :unbalanced} = state) do
    addr = target_addr || state.slave_address
    pll = PrimaryUnbalanced.send_link_test(state.link_layer, addr)
    {:reply, :ok, step_link_layer(%{state | link_layer: pll})}
  end

  def handle_call({:send_link_test, _target_addr}, _from, %{mode: :balanced} = state) do
    bll = %{state.link_layer | send_link_test: true}
    {:reply, :ok, step_link_layer(%{state | link_layer: bll})}
  end

  def handle_call(:send_link_test, from, state) do
    handle_call({:send_link_test, nil}, from, state)
  end

  def handle_call({:send_process_command, cot, ca, io, target_addr}, _from, state) do
    asdu =
      ASDU.new(InformationObject.type_id(io),
        cot: cot,
        oa: state.al_params.originator_address,
        ca: ca,
        objects: [io]
      )

    addr = target_addr || state.slave_address

    case do_send_asdu(state, asdu, addr) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call({:send_process_command, cot, ca, io}, from, state) do
    handle_call({:send_process_command, cot, ca, io, nil}, from, state)
  end

  def handle_call({:send_asdu, asdu, target_addr}, _from, state) do
    addr = target_addr || state.slave_address

    case do_send_asdu(state, asdu, addr) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call({:set_dir, dir}, _from, state) do
    ll =
      case state.mode do
        :balanced -> Balanced.set_dir(state.link_layer, dir)
        _ -> state.link_layer
      end

    {:reply, :ok, %{state | dir: dir, link_layer: ll}}
  end

  def handle_call({:set_initiate_link, mode}, _from, state) do
    ll =
      case state.mode do
        :balanced -> Balanced.set_initiate_link(state.link_layer, mode)
        _ -> state.link_layer
      end

    {:reply, :ok, %{state | link_layer: ll}}
  end

  def handle_call({:set_own_address, addr}, _from, state) do
    ll =
      case state.mode do
        :balanced -> %{state.link_layer | address: addr}
        _ -> state.link_layer
      end

    {:reply, :ok, %{state | own_address: addr, link_layer: ll}}
  end

  def handle_call({:set_idle_timeout, timeout_ms}, _from, state) do
    ll =
      case state.mode do
        :balanced -> %{state.link_layer | idle_timeout: timeout_ms}
        _ -> state.link_layer
      end

    {:reply, :ok, %{state | link_layer: ll}}
  end

  def handle_call(:get_al_params, _from, state), do: {:reply, state.al_params, state}
  def handle_call(:get_ll_params, _from, state), do: {:reply, state.ll_params, state}

  @impl true
  def handle_info({:cs101_transport_data, _ref, data}, state) do
    {:noreply, handle_incoming_bytes(state, data)}
  end

  def handle_info({:circuits_uart, _port, data}, state) when is_binary(data) do
    {:noreply, handle_incoming_bytes(state, data)}
  end

  def handle_info({:circuits_uart, port, {:error, reason}}, state) do
    handle_uart_io_error(state, port, reason)
  end

  def handle_info(:reopen_uart, %{managed_transport?: true, transport: nil} = state) do
    case Transport.UART.open(state.tty, Keyword.put(state.uart_opts, :role, :master)) do
      {:ok, transport} ->
        {:noreply,
         %{
           state
           | transport: transport,
             reopen_ref: nil,
             recv_buffer: <<>>,
             recv_buffer_updated_at: nil
         }}

      {:error, _reason} ->
        ref = Process.send_after(self(), :reopen_uart, state.uart_reopen_ms)
        {:noreply, %{state | reopen_ref: ref}}
    end
  end

  def handle_info(:auto_poll, %{mode: :unbalanced, auto_poll_ms: ms} = state)
      when is_integer(ms) and ms > 0 do
    pll =
      Enum.reduce(state.link_layer.slave_order, state.link_layer, fn addr, acc ->
        sc = Map.get(acc.slaves, addr)

        if sc != nil and not sc.waiting_for_response and
             PrimaryUnbalanced.is_channel_available?(acc, addr) do
          PrimaryUnbalanced.request_class_2(acc, addr)
        else
          acc
        end
      end)

    state = step_link_layer(%{state | link_layer: pll})
    auto_poll_ref = Process.send_after(self(), :auto_poll, ms)
    {:noreply, %{state | auto_poll_ref: auto_poll_ref}}
  end

  def handle_info(:tick, state) do
    state = if state.transport != nil, do: step_link_layer(state), else: state
    tick_ref = Process.send_after(self(), :tick, state.tick_interval_ms)
    {:noreply, %{state | tick_ref: tick_ref}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.tick_ref, do: Process.cancel_timer(state.tick_ref)
    if state.auto_poll_ref, do: Process.cancel_timer(state.auto_poll_ref)
    if state.reopen_ref, do: Process.cancel_timer(state.reopen_ref)

    if state.managed_transport? and state.transport != nil do
      Transport.close(state.transport)
    end

    :ok
  end

  defp handle_uart_io_error(state, port, reason) do
    transport_mod = if state.transport, do: elem(state.transport, 0), else: Transport.UART

    Telemetry.execute(
      [:iec60870, :cs101, :transport],
      %{system_time: System.system_time()},
      %{
        protocol: :cs101,
        role: :master,
        pid: self(),
        transport: transport_mod,
        port_name: state.tty || port,
        stage: :io_error,
        result: :error,
        reason: reason
      }
    )

    addrs =
      case state.mode do
        :unbalanced ->
          case state.link_layer.slave_order do
            [] -> [state.slave_address]
            list -> list
          end

        :balanced ->
          [state.slave_address]
      end

    state =
      Enum.reduce(addrs, state, fn addr, acc ->
        notify_link_state(acc, addr, :error)
      end)

    if is_pid(state.owner) do
      send(state.owner, {:iec60870_cs101_master, self(), {:transport_error, reason}})
    end

    case state.uart_error_policy do
      :stop ->
        {:stop, {:uart_error, reason}, state}

      :reopen when state.managed_transport? ->
        if state.transport != nil, do: Transport.close(state.transport)
        if state.reopen_ref, do: Process.cancel_timer(state.reopen_ref)
        ref = Process.send_after(self(), :reopen_uart, state.uart_reopen_ms)
        {:noreply, %{state | transport: nil, reopen_ref: ref}}

      _ ->
        {:noreply, state}
    end
  end

  # ===========================================================================
  # Internal Logic
  # ===========================================================================

  defp do_send_asdu(%{mode: :unbalanced} = state, asdu, slave_addr) do
    case ASDU.encode(asdu, state.al_params) do
      {:ok, asdu_bin} ->
        pll =
          if IEC60870.CS101.LinkLayer.is_broadcast?(state.ll_params, slave_addr) do
            PrimaryUnbalanced.enqueue_no_reply(state.link_layer, slave_addr, asdu_bin)
          else
            PrimaryUnbalanced.enqueue_confirmed(state.link_layer, slave_addr, asdu_bin)
          end

        {:ok, step_link_layer(%{state | link_layer: pll})}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp do_send_asdu(%{mode: :balanced} = state, asdu, _slave_addr) do
    if Queue.full?(state.user_data_queue) do
      Telemetry.execute(
        [:iec60870, :cs101, :queue],
        %{queue_size: state.user_data_queue.max_size, dropped_count: 1},
        %{
          protocol: :cs101,
          role: :master,
          pid: self(),
          queue: :user_data,
          event: :overflow_drop
        }
      )
    end

    {:ok, new_q} = Queue.enqueue(state.user_data_queue, asdu)
    {:ok, step_link_layer(%{state | user_data_queue: new_q})}
  end

  defp handle_incoming_bytes(state, data) do
    Telemetry.raw_frame(
      :cs101,
      :received,
      if(match?({Transport.VirtualBus, _}, state.transport), do: :virtual, else: :uart),
      data
    )

    if state.raw_message_handler do
      state.raw_message_handler.(self(), data, false)
    end

    buf = state.recv_buffer <> data
    now = now_ms()
    {frames, errors, rest} = Frame.extract_stream(buf, state.ll_params.address_length)

    emit_frame_decode_errors(state, errors, byte_size(buf))

    state0 = %{
      state
      | recv_buffer: rest,
        recv_buffer_updated_at: if(rest == <<>>, do: nil, else: now)
    }

    if frames != [] do
      state1 = Enum.reduce(frames, state0, &process_frame(&2, &1))
      step_link_layer(state1)
    else
      state0
    end
  end

  defp emit_frame_decode_errors(_state, [], _byte_count), do: :ok

  defp emit_frame_decode_errors(state, errors, byte_count) do
    transport_mod = if state.transport, do: elem(state.transport, 0), else: nil

    Enum.each(errors, fn reason ->
      Telemetry.execute(
        [:iec60870, :cs101, :decode_error],
        %{count: 1, byte_count: byte_count},
        %{
          protocol: :cs101,
          role: :master,
          direction: :received,
          pid: self(),
          transport: transport_mod,
          stage: :frame_decode,
          reason: reason
        }
      )
    end)
  end

  defp maybe_recover_stale_buffer(%{recv_buffer: <<>>} = state, _now), do: state

  defp maybe_recover_stale_buffer(state, now) do
    stale_due? =
      ack_timeout_imminent?(state, now) or
        (state.recv_buffer_updated_at != nil and
           now - state.recv_buffer_updated_at > state.ll_params.timeout_for_ack)

    if stale_due? do
      buf = state.recv_buffer

      {frames, errors, rest} =
        Frame.recover_stale_buffer(
          buf,
          state.ll_params.address_length,
          state.ll_params.use_single_char_ack
        )

      emit_frame_decode_errors(state, errors, byte_size(buf))

      state0 = %{
        state
        | recv_buffer: rest,
          recv_buffer_updated_at: if(rest == <<>>, do: nil, else: now)
      }

      Enum.reduce(frames, state0, &process_frame(&2, &1))
    else
      state
    end
  end

  defp ack_timeout_imminent?(%{mode: :balanced, link_layer: bll}, now) do
    bll.waiting_for_response and now - bll.last_send_time > bll.ll_params.timeout_for_ack
  end

  defp ack_timeout_imminent?(%{mode: :unbalanced, link_layer: pll}, now) do
    Enum.any?(Map.values(pll.slaves), fn sc ->
      sc.waiting_for_response and now - sc.last_send_time > pll.ll_params.timeout_for_ack
    end)
  end

  defp process_frame(%{mode: :unbalanced} = state, frame) do
    now = now_ms()

    {pll, user_data_events, state_changes} =
      PrimaryUnbalanced.handle_frame(state.link_layer, frame, now)

    state = %{state | link_layer: pll}
    state = notify_link_states(state, state_changes)

    Enum.each(user_data_events, fn {addr, asdu_bin} ->
      case ASDU.decode(asdu_bin, state.al_params) do
        {:ok, asdu} ->
          notify_asdu(state, addr, asdu)

        {:error, reason} ->
          Telemetry.execute(
            [:iec60870, :cs101, :decode_error],
            %{count: 1, byte_count: byte_size(asdu_bin)},
            %{
              protocol: :cs101,
              role: :master,
              direction: :received,
              pid: self(),
              address: addr,
              stage: :asdu_decode,
              reason: reason
            }
          )
      end
    end)

    state
  end

  defp process_frame(%{mode: :balanced} = state, frame) do
    now = now_ms()

    callbacks = %{
      handle_user_data: fn st, asdu_bin ->
        case ASDU.decode(asdu_bin, st.al_params) do
          {:ok, asdu} ->
            notify_asdu(st, 0, asdu)

          {:error, reason} ->
            Telemetry.execute(
              [:iec60870, :cs101, :decode_error],
              %{count: 1, byte_count: byte_size(asdu_bin)},
              %{
                protocol: :cs101,
                role: :master,
                direction: :received,
                pid: self(),
                address: st.slave_address,
                stage: :asdu_decode,
                reason: reason
              }
            )
        end

        st
      end
    }

    {bll, state1, frames_to_send, state_changes} =
      Balanced.handle_frame(state.link_layer, frame, state, callbacks, now)

    state2 = %{state1 | link_layer: bll}
    send_frames(state2, frames_to_send)
    notify_link_states(state2, state_changes)
  end

  defp step_link_layer(%{mode: :unbalanced} = state) do
    now = now_ms()
    state = maybe_recover_stale_buffer(state, now)
    {pll, frames_to_send, state_changes} = PrimaryUnbalanced.run(state.link_layer, now)
    state = %{state | link_layer: pll}
    send_frames(state, frames_to_send)
    notify_link_states(state, state_changes)
  end

  defp step_link_layer(%{mode: :balanced} = state) do
    now = now_ms()
    state = maybe_recover_stale_buffer(state, now)

    pop_fun = fn st ->
      case Queue.dequeue(st.user_data_queue) do
        {:ok, asdu, next_q} ->
          case ASDU.encode(asdu, st.al_params) do
            {:ok, bin} -> {bin, %{st | user_data_queue: next_q}}
            {:error, _} -> {nil, %{st | user_data_queue: next_q}}
          end

        :empty ->
          {nil, st}
      end
    end

    {bll, state1, frames_to_send, state_changes} =
      Balanced.run(state.link_layer, state, pop_fun, now)

    state2 = %{state1 | link_layer: bll}
    send_frames(state2, frames_to_send)
    notify_link_states(state2, state_changes)
  end

  defp send_frames(%{transport: nil}, _frames), do: :ok

  defp send_frames(state, frames) do
    Enum.each(frames, fn frame ->
      case Frame.encode(frame, state.ll_params.address_length) do
        {:ok, bin} ->
          Telemetry.raw_frame(
            :cs101,
            :sent,
            if(match?({Transport.VirtualBus, _}, state.transport), do: :virtual, else: :uart),
            bin
          )

          if state.raw_message_handler do
            state.raw_message_handler.(self(), bin, true)
          end

          start_mono = System.monotonic_time()
          res = Transport.send_data(state.transport, bin)
          duration = System.monotonic_time() - start_mono

          {result, reason} =
            case res do
              :ok -> {:ok, nil}
              {:error, r} -> {:error, r}
            end

          Telemetry.execute(
            [:iec60870, :cs101, :frame_send],
            %{duration: duration, byte_count: byte_size(bin)},
            %{
              protocol: :cs101,
              role: :master,
              direction: :sent,
              pid: self(),
              transport: elem(state.transport, 0),
              address: frame_address(frame, state),
              frame_type: frame_type(frame),
              result: result,
              reason: reason
            }
          )

          if result == :error do
            Telemetry.execute(
              [:iec60870, :cs101, :transport],
              %{system_time: System.system_time(), byte_size: byte_size(bin)},
              %{
                protocol: :cs101,
                role: :master,
                pid: self(),
                transport: elem(state.transport, 0),
                stage: :io_error,
                result: :error,
                reason: reason
              }
            )
          end

        {:error, _} ->
          :ok
      end
    end)
  end

  defp notify_asdu(state, slave_addr, asdu) do
    Telemetry.execute(
      [:iec60870, :cs101, :asdu],
      %{count: 1, num_elements: length(asdu.objects || [])},
      %{
        pid: self(),
        direction: :received,
        slave_address: slave_addr,
        type_id: asdu.type_id,
        cot: asdu.cot,
        ca: asdu.ca,
        asdu: asdu
      }
    )

    if is_function(state.asdu_handler, 3) do
      state.asdu_handler.(self(), slave_addr, asdu)
    end

    if is_pid(state.owner) do
      send(state.owner, {:iec60870_cs101_master, self(), {:asdu, slave_addr, asdu}})
    end
  end

  defp notify_link_states(state, []), do: state

  defp notify_link_states(state, state_changes) do
    Enum.reduce(state_changes, state, fn {addr, new_ls}, acc ->
      notify_link_state(acc, addr, new_ls)
    end)
  end

  defp notify_link_state(state, slave_addr, new_state) do
    prev_state = Map.get(state.link_states, slave_addr, :idle)
    {reason, retry_count} = link_state_diagnostics(state, slave_addr)

    Telemetry.execute(
      [:iec60870, :cs101, :link_state],
      %{system_time: System.system_time(), retry_count: retry_count},
      %{
        protocol: :cs101,
        role: :master,
        pid: self(),
        address: slave_addr,
        previous_state: prev_state,
        link_state: new_state,
        reason: reason
      }
    )

    if reason in [:ack_timeout, :retry_exhausted, :idle_timeout, :remote_reset_timeout] do
      Telemetry.execute(
        [:iec60870, :cs101, :timer],
        %{system_time: System.system_time(), retry_count: retry_count},
        %{
          protocol: :cs101,
          role: :master,
          pid: self(),
          address: slave_addr,
          timer: reason,
          reason: reason,
          action: if(reason == :idle_timeout, do: :idle, else: :reset_link)
        }
      )
    end

    if is_function(state.link_state_handler, 3) do
      state.link_state_handler.(self(), slave_addr, new_state)
    end

    if is_pid(state.owner) do
      send(state.owner, {:iec60870_cs101_master, self(), {:link_state, slave_addr, new_state}})
    end

    %{state | link_states: Map.put(state.link_states, slave_addr, new_state)}
  end

  defp frame_type(:single_char_ack), do: :single_char_ack
  defp frame_type({:fixed_frame, _, _}), do: :fixed_frame
  defp frame_type({:variable_frame, _, _, _}), do: :variable_frame

  defp frame_address({:fixed_frame, _, addr}, _state), do: addr
  defp frame_address({:variable_frame, _, addr, _}, _state), do: addr
  defp frame_address(_, state), do: state.slave_address

  defp link_state_diagnostics(%{mode: :unbalanced, link_layer: pll}, slave_addr) do
    case Map.get(pll.slaves, slave_addr) do
      nil -> {nil, 0}
      sc -> {sc.last_change_reason, sc.retry_count}
    end
  end

  defp link_state_diagnostics(%{mode: :balanced, link_layer: bll}, _slave_addr) do
    {bll.last_change_reason, bll.retry_count}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
