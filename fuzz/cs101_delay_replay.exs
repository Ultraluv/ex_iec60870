# Usage:
#   MIX_ENV=test mix run fuzz/cs101_delay_replay.exs
#   MIX_ENV=test mix run fuzz/cs101_delay_replay.exs 30073 2000
# In-memory CS101 traffic only. No serial devices, files, sockets or control outputs.
defmodule Loopback101 do
  @behaviour IEC60870.CS101.Transport
  def send_data(owner, bytes) do
    send(owner, {:tx, self(), bytes, System.monotonic_time(:millisecond)})
    :ok
  end

  def close(_), do: :ok
end

defmodule DelayReplay101 do
  alias IEC60870.CS101.{Master, Slave, Frame}
  alias IEC60870.CS101.LinkLayer.{Balanced, PrimaryUnbalanced}
  alias IEC60870.LinkLayerParameters

  @ll %LinkLayerParameters{
    address_length: 2,
    use_single_char_ack: false,
    timeout_for_ack: 1000,
    timeout_repeat: 3000,
    timeout_link_state: 5000
  }
  @ack Base.decode16!("100001000116")
  @bad Base.decode16!("100001000016")
  @stale Base.decode16!("68505068")

  def run(seed, rounds) when rounds > 0 do
    IO.puts(
      "version=#{Application.spec(:ex_iec60870, :vsn)} OTP=#{System.otp_release()} Elixir=#{System.version()} seed=#{seed} rounds=#{rounds}"
    )

    true = fixed(0, 2) == @ack
    # Both roles receive a request for link status. Each valid request must
    # produce exactly one FC11, even if nothing else arrives on the UART.

    stream =
      for role <- [Master, Slave],
          {{group, width, parts, number}, i} <- cases(role, seed, rounds) do
        expected = List.duplicate(fixed(if(role == Master, do: 0x8B, else: 0x0B), width), number)
        actual = run_stream(role, width, parts)

        {{role, group}, expected == actual,
         %{index: i, width: width, rx: hex(parts), expected: hex(expected), actual: hex(actual)}}
      end

    results = stream ++ embedded_checks() ++ link_checks() ++ timed_checks()
    failed = Enum.reject(results, &elem(&1, 1))
    IO.inspect(Enum.frequencies_by(failed, &elem(&1, 0)), label: "Failures by role/group")

    for {key, _, details} <- Enum.uniq_by(failed, &elem(&1, 0)) do
      IO.inspect({key, details}, limit: :infinity, charlists: :as_lists)
    end

    IO.puts(
      "total=#{length(results)} pass=#{length(results) - length(failed)} fail=#{length(failed)}"
    )

    if failed != [], do: System.halt(1)
  end

  # Construct the oracle independently of Frame.encode/decode/extract_frames.
  defp fixed(ctrl, width) do
    address =
      case width do
        0 -> <<>>
        1 -> <<1>>
        2 -> <<1, 0>>
      end

    cs = rem(ctrl + if(width == 0, do: 0, else: 1), 256)
    <<16, ctrl, address::binary, cs, 22>>
  end

  defp corrupt(frame) do
    {head, <<cs, 22>>} = :erlang.split_binary(frame, byte_size(frame) - 2)
    head <> <<Bitwise.bxor(cs, 1), 22>>
  end

  defp hex(parts), do: Enum.map(parts, &Base.encode16/1)
  defp cuts(<<x>>), do: [[<<x>>]]

  defp cuts(<<x, tail::binary>>) do
    for [first | rest] = chunks <- cuts(tail),
        parts <- [[<<x>> | chunks], [<<x, first::binary>> | rest]],
        do: parts
  end

  defp cases(role, seed, rounds) do
    :rand.seed(:exsss, {seed, 101, 11})
    # The peer uses the opposite DIR. Both endpoints use link address 1.
    ctrl = if role == Master, do: 0x49, else: 0xC9
    Enum.with_index(fixed_cases(ctrl) ++ Enum.map(1..rounds, &generate(&1, ctrl)), 1)
  end

  defp fixed_cases(ctrl) do
    for width <- 0..2,
        good = fixed(ctrl, width),
        {group, data, count} <- [
          {:clean, good, 1},
          {:noise, <<255>> <> good, 1},
          {:bad_checksum, corrupt(good) <> good, 1},
          {:two_valid, good <> good, 2},
          {:mid_noise, good <> <<255>> <> good, 2},
          {:bad_only, corrupt(good), 0},
          {:bad_header, <<104, 3, 4, 104>> <> good, 1},
          {:overlap, <<16, 0>> <> good, 1}
        ],
        parts <- if(group in [:noise, :clean], do: cuts(data), else: [[data]]),
        do: {group, width, parts, count}
  end

  defp generate(i, ctrl) do
    w = :rand.uniform(3) - 1
    good = fixed(ctrl, w)
    # No 0x10, 0x68 or 0xE5 in noise. No accidental second frame.
    noise = for _ <- 1..:rand.uniform(12), into: <<>>, do: <<Enum.random([0, 17, 51, 85, 255])>>

    {group, bytes, n} =
      case rem(i, 5) do
        0 -> {:random_noise, noise <> good, 1}
        1 -> {:random_bad, corrupt(good) <> good, 1}
        2 -> {:random_two, good <> noise <> good, 2}
        3 -> {:random_invalid, noise <> corrupt(good), 0}
        4 -> {:random_split, good, 1}
      end

    {group, w, split(bytes), n}
  end

  defp split(<<>>), do: []

  defp split(bytes) do
    {a, b} = :erlang.split_binary(bytes, :rand.uniform(min(byte_size(bytes), 9)))
    [a | split(b)]
  end

  defp with_peer(role, opts, fun) do
    {:ok, pid} = role.start_link([transport: {Loopback101, self()}, mode: :balanced] ++ opts)

    try do
      fun.(pid)
    after
      GenServer.stop(pid)
    end
  end

  defp run_stream(role, width, parts) do
    opts = [
      ll_params: %{@ll | address_length: width},
      initiate_link: false,
      auto_link_test: false
    ]

    with_peer(role, opts, fn pid ->
      for part <- parts, do: rx(pid, part)
      _ = :sys.get_state(pid)
      drain(pid, [])
    end)
  end

  defp rx(pid, b), do: send(pid, {:circuits_uart, "memory", b})

  defp drain(pid, acc) do
    receive do
      {:tx, ^pid, b, _} -> drain(pid, [b | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp ack_frame(bytes) do
    {:ok, frame} = Frame.decode(bytes, 2)
    frame
  end

  # A complete fixed ACK and E5 are both legal payload bytes of this frame.
  # Withhold the last part at every cut. No inner frame may escape.
  defp embedded_checks do
    data = <<9, 2, 3, 0, 1, 0>> <> @ack <> <<229, 0, 0, 16, 104, 0>>
    body = <<0x73, 1, 0>> <> data
    l = byte_size(body)
    cs = rem(Enum.sum(:binary.bin_to_list(body)), 256)
    full = <<104, l, l, 104>> <> body <> <<cs, 22>>

    for i <- 1..(byte_size(full) - 1) do
      {a, b} = :erlang.split_binary(full, i)

      with_peer(
        Master,
        [ll_params: @ll, initiate_link: false, asdu_handler: fn _, _, _ -> :ok end],
        fn pid ->
          rx(pid, a)
          first = :sys.get_state(pid)
          earlier = drain(pid, [])
          rx(pid, b)
          last = :sys.get_state(pid)
          later = drain(pid, [])

          ok =
            first.recv_buffer == a and earlier == [] and last.recv_buffer == <<>> and
              later == [fixed(128, 2)]

          {:embedded, ok, %{cut: i, rx: hex([a, b]), tx: hex(earlier ++ later)}}
        end
      )
    end
  end

  defp link_checks do
    b = Balanced.new(1, 1, true, @ll)
    ready = %{b | state: :available, primary_state: :pll_link_layers_available}

    pop = fn
      [h | t] -> {h, t}
      [] -> {nil, []}
    end

    {a, q, [orig], _} = Balanced.run(ready, [<<1>>, <<2>>], pop, 0)
    {_, _, [], _} = Balanced.run(a, q, pop, 1000)
    {rep, q, [^orig], _} = Balanced.run(a, q, pop, 1020)
    {rep2, _, [^orig], _} = Balanced.run(rep, q, pop, 2040)
    {expired, _, [], _} = Balanced.run(rep2, q, pop, 3060)
    {avail, q, [], _} = Balanced.handle_frame(rep, ack_frame(@ack), q, %{}, 1120)
    {next, [], [_], _} = Balanced.run(avail, q, pop, 1120)
    # Same-address late ACK and single-char policy are observations, not hard
    # assertions. The wire has no request identifier. Do not reject all repeats.
    checks =
      for {tag, bytes, expected_wait} <- [
            {:own_ack, @ack, false},
            {:wrong_address, Base.decode16!("100002000216"), true},
            {:wrong_dir, Base.decode16!("108001008116"), true},
            {:late_identical, @ack, nil},
            {:e5, <<229>>, nil}
          ] do
        state = if tag == :late_identical, do: next, else: a
        {after_rx, _, _, _} = Balanced.handle_frame(state, ack_frame(bytes), [], %{}, 1140)

        info = %{
          rx: Base.encode16(bytes),
          waiting: after_rx.waiting_for_response,
          before: state.last_sent_asdu_bin,
          after_rx: after_rx.last_sent_asdu_bin
        }

        if is_nil(expected_wait) do
          IO.inspect({tag, info}, label: "Observation")
          []
        else
          held = after_rx.last_sent_asdu_bin == state.last_sent_asdu_bin
          [{tag, after_rx.waiting_for_response == expected_wait and held == expected_wait, info}]
        end
      end

    # A repeated confirmed frame must be acknowledged twice but delivered once.
    peer = Balanced.new(1, 1, false, @ll)
    cb = %{handle_user_data: fn n, _ -> n + 1 end}
    {peer, n, [ack], _} = Balanced.handle_frame(peer, orig, 0, cb, 0)
    {_, count, [^ack], _} = Balanced.handle_frame(peer, orig, n, cb, 1020)
    pll = PrimaryUnbalanced.new(@ll) |> PrimaryUnbalanced.add_slave(1)
    sc = %{pll.slaves[1] | state: :available, primary_state: :pll_link_layers_available}
    pll = %{pll | slaves: %{1 => sc}}
    {poll, [req], _} = PrimaryUnbalanced.run(PrimaryUnbalanced.request_class_2(pll, 1), 0)
    {poll, [^req], _} = PrimaryUnbalanced.run(poll, 1020)
    {poll, [^req], _} = PrimaryUnbalanced.run(poll, 2040)
    {poll, [], _} = PrimaryUnbalanced.run(poll, 3060)
    {new_poll, _, _} = PrimaryUnbalanced.run(PrimaryUnbalanced.request_class_1(pll, 1), 3400)
    fc8 = {:variable_frame, Frame.decode_control(8), 1, <<1, 2, 3>>}

    for {name, s} <- [idle: pll, new_class1: new_poll] do
      {s, events, _} = PrimaryUnbalanced.handle_frame(s, fc8, 3430)
      IO.inspect({:late_fc8, name, s.slaves[1].state, events}, label: "Observation")
    end

    List.flatten(checks) ++
      [
        {:balanced_retries, expired.last_change_reason == :retry_exhausted,
         expired.last_change_reason},
        {:unbalanced_retries, poll.slaves[1].last_change_reason == :retry_exhausted,
         poll.slaves[1].last_change_reason},
        {:duplicate_fcb, count == 1, count}
      ]
  end

  defp take_tx(pid) do
    receive do
      {:tx, ^pid, b, t} -> {b, t}
    after
      1500 -> raise "no outgoing frame"
    end
  end

  # Real GenServer tick and monotonic time. Probe the queue at a barrier,
  # without injecting a dummy byte to force the parser to make progress.
  defp timed_checks do
    for {name, rxs, at, expected} <- [
          {:split_600, [{0, <<16, 0, 1>>}, {600, <<0, 1, 22>>}], 750, 0},
          {:late_1200, [{1200, @ack}], 1400, 1},
          {:noise_ack, [{0, <<255>> <> @ack}], 1200, 0},
          {:bad_ack, [{0, @bad <> @ack}], 1200, 0},
          {:masked_ack, [{0, @stale <> @ack}], 1200, 0},
          {:masked_retries, [{0, @stale <> @ack}, {1150, @ack}, {2100, @ack}], 3300, 0}
        ] do
      with_peer(Master, [ll_params: @ll], fn pid ->
        {_, _} = take_tx(pid)
        rx(pid, Base.decode16!("100B01000C16"))
        {_, _} = take_tx(pid)
        rx(pid, @ack)
        :available = :sys.get_state(pid).link_layer.state
        :ok = Master.send_interrogation_command(pid, :activation, 1, 20)
        {orig, t} = take_tx(pid)
        for {ms, part} <- rxs, do: Process.send_after(pid, {:circuits_uart, "memory", part}, ms)
        ref = make_ref()
        Process.send_after(self(), ref, at)

        receive do
          ^ref -> :ok
        end

        state = :sys.get_state(pid)
        txs = drain(pid, [])

        info = %{
          elapsed: System.monotonic_time(:millisecond) - t,
          rx: Enum.map(rxs, fn {ms, b} -> {ms, Base.encode16(b)} end),
          tx: Base.encode16(orig),
          later_tx: hex(txs),
          buffer: Base.encode16(state.recv_buffer),
          state: state.link_layer.primary_state
        }

        ok =
          state.link_layer.primary_state == :pll_link_layers_available and
            txs == List.duplicate(orig, expected) and state.recv_buffer == <<>>

        {name, ok, info}
      end)
    end
  end
end

{seed, rounds} =
  case System.argv() do
    [s, r] -> {String.to_integer(s), String.to_integer(r)}
    [s] -> {String.to_integer(s), 500}
    [] -> {101, 500}
  end

DelayReplay101.run(seed, rounds)
