defmodule IEC60870.Issue32Test do
  use ExUnit.Case, async: false

  alias IEC60870.CS104.{Connection, Slave}

  test "CS104.Slave survives client instant RST and acceptor crash, continuing to accept connections" do
    {:ok, slave} = Slave.start_link(port: 0, owner: self())
    on_exit(fn -> if Process.alive?(slave), do: GenServer.stop(slave) end)
    {:ok, port} = Slave.get_port(slave)

    # 1. Rapid connect + linger RST (abortive close)
    for _ <- 1..5 do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, linger: {true, 0}])
      :gen_tcp.close(sock)
    end

    assert Process.alive?(slave)
    assert Slave.is_running?(slave)

    # 2. Simulate acceptor crash — slave must respawn acceptor and stay alive
    %{acceptor_pid: old_acceptor} = :sys.get_state(slave)
    assert is_pid(old_acceptor)
    Process.exit(old_acceptor, :kill)

    # Wait briefly for respawn
    Process.sleep(50)
    assert Process.alive?(slave)
    %{acceptor_pid: new_acceptor} = :sys.get_state(slave)
    assert is_pid(new_acceptor) and new_acceptor != old_acceptor

    # 3. Healthy client can still connect and STARTDT
    {:ok, conn} = Connection.start_link(host: "127.0.0.1", port: port, owner: self())
    on_exit(fn -> if Process.alive?(conn), do: GenServer.stop(conn) end)
    assert :ok = Connection.connect(conn)
    assert :ok = Connection.send_start_dt(conn)
    assert_receive {:iec60870_cs104, ^conn, {:connection_event, :startdt_con_received}}, 1_000
  end

  test "CS104.Slave TLS slow handshake client does not block subsequent healthy TLS client" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "ex_iec60870_tls_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    cert_path = Path.join(tmp_dir, "cert.pem")
    key_path = Path.join(tmp_dir, "key.pem")

    on_exit(fn -> File.rm_rf(tmp_dir) end)

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-keyout",
          key_path,
          "-out",
          cert_path,
          "-days",
          "1",
          "-nodes",
          "-subj",
          "/CN=localhost"
        ],
        stderr_to_stdout: true
      )

    {:ok, slave} =
      Slave.start_link(
        port: 0,
        owner: self(),
        tls_opts: [
          certfile: String.to_charlist(cert_path),
          keyfile: String.to_charlist(key_path)
        ]
      )

    on_exit(fn -> if Process.alive?(slave), do: GenServer.stop(slave) end)
    {:ok, port} = Slave.get_port(slave)

    # Slow/stalled client: opens TCP socket to TLS port and never sends ClientHello
    {:ok, slow_sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(slow_sock) end)

    # Give accept_loop a moment to hand off slow_sock to its ConnectionWorker
    Process.sleep(50)

    # Healthy TLS client connects right away and must NOT wait 10s for slow_sock's handshake timeout
    t0 = System.monotonic_time(:millisecond)

    {:ok, conn} =
      Connection.start_link(
        host: "127.0.0.1",
        port: port,
        owner: self(),
        tls_opts: [verify: :verify_none]
      )

    on_exit(fn -> if Process.alive?(conn), do: GenServer.stop(conn) end)

    assert :ok = Connection.connect(conn)
    assert :ok = Connection.send_start_dt(conn)
    assert_receive {:iec60870_cs104, ^conn, {:connection_event, :startdt_con_received}}, 1_500

    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed < 2_500
  end

  test "CS104.Slave enforces max_buffer_bytes and emits :buffer_overflow decode_error" do
    test_pid = self()
    handler_id = "issue32-slave-overflow-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:iec60870, :cs104, :decode_error],
      fn _event, meas, meta, _ -> send(test_pid, {:decode_error, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, slave} = Slave.start_link(port: 0, owner: self(), max_buffer_bytes: 32)
    on_exit(fn -> if Process.alive?(slave), do: GenServer.stop(slave) end)
    {:ok, port} = Slave.get_port(slave)

    {:ok, raw} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(raw) end)

    # Send an incomplete APCI frame (start byte 0x68, length 200) whose payload exceeds 32 bytes
    payload = <<0x68, 200>> <> :binary.copy(<<0x00>>, 40)
    assert :ok = :gen_tcp.send(raw, payload)

    assert_receive {:decode_error, %{count: 1}, %{role: :server, reason: :buffer_overflow}}, 1_000
    assert {:error, :closed} = :gen_tcp.recv(raw, 0, 1_000)
  end

  test "CS104.Connection enforces max_buffer_bytes and emits :buffer_overflow decode_error" do
    test_pid = self()
    handler_id = "issue32-client-overflow-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:iec60870, :cs104, :decode_error],
      fn _event, meas, meta, _ -> send(test_pid, {:decode_error, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)

    server_task =
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listen, 2_000)
        # Send incomplete frame exceeding client's max_buffer_bytes (32)
        :gen_tcp.send(sock, <<0x68, 200>> <> :binary.copy(<<0x00>>, 40))
        :gen_tcp.recv(sock, 0, 1_000)
        :gen_tcp.close(sock)
      end)

    {:ok, conn} =
      Connection.start_link(host: "127.0.0.1", port: port, owner: self(), max_buffer_bytes: 32)

    on_exit(fn -> if Process.alive?(conn), do: GenServer.stop(conn) end)

    assert :ok = Connection.connect(conn)

    assert_receive {:decode_error, %{count: 1}, %{role: :client, reason: :buffer_overflow}}, 1_000
    assert_receive {:iec60870_cs104, ^conn, {:connection_event, :closed}}, 1_000
    Task.await(server_task, 2_000)
  end

  test "CS104.Connection.resolve_tls_opts defaults to verify_peer, system CA, and SNI" do
    opts = Connection.resolve_tls_opts(~c"scada.example.com.", [])
    assert Keyword.get(opts, :verify) == :verify_peer
    assert Keyword.get(opts, :server_name_indication) == ~c"scada.example.com"
    assert Keyword.has_key?(opts, :cacerts)

    # IP addresses do not inject SNI
    ip_opts = Connection.resolve_tls_opts(~c"127.0.0.1", [])
    assert Keyword.get(ip_opts, :verify) == :verify_peer
    refute Keyword.has_key?(ip_opts, :server_name_indication)

    # Explicit verify_none is preserved and does not inject cacerts
    insecure = Connection.resolve_tls_opts(~c"scada.example.com", verify: :verify_none)
    assert Keyword.get(insecure, :verify) == :verify_none
    refute Keyword.has_key?(insecure, :cacerts)

    # Explicit cacertfile keeps verify_peer without overriding cacerts
    custom_ca = Connection.resolve_tls_opts(~c"scada.example.com", cacertfile: ~c"/tmp/ca.pem")
    assert Keyword.get(custom_ca, :verify) == :verify_peer
    assert Keyword.get(custom_ca, :cacertfile) == ~c"/tmp/ca.pem"
    refute Keyword.has_key?(custom_ca, :cacerts)
  end
end
