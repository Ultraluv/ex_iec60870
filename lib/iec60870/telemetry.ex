defmodule IEC60870.Telemetry do
  @moduledoc """
  Telemetry integration for IEC 60870 protocol events and metrics.

  Emits events using `:telemetry` if `:telemetry` application is loaded and available.
  If `:telemetry` is not present in the runtime, invocations degrade gracefully into no-ops.

  ## Supported Events

  ### Raw Message Events:
  - `[:iec60870, :cs104, :raw_message]`
  - `[:iec60870, :cs101, :raw_message]`
    - Measurements: `%{byte_size: non_neg_integer()}`
    - Metadata: `%{pid: pid(), direction: :sent | :received, transport: atom(), bytes: binary(), redacted?: false, summary: nil}`
    - Disabled by default. Call `set_raw_frame(true)` to enable these events at runtime.

  ### ASDU Events:
  - `[:iec60870, :cs104, :asdu]`
  - `[:iec60870, :cs101, :asdu]`
    - Measurements: `%{count: 1, num_elements: non_neg_integer()}`
    - Metadata: `%{pid: pid(), direction: :sent | :received, type_id: atom() | non_neg_integer(), cot: atom() | non_neg_integer(), ca: non_neg_integer(), asdu: struct()}`

  ### Connection & Link Events:
  - `[:iec60870, :cs104, :connection_event]`
    - Measurements: `%{system_time: integer()}` (plus `duration: integer()` in `:native` monotonic units on connect, `unacked_count: non_neg_integer()` on close)
    - Metadata: `%{protocol: :cs104, role: :client | :server, pid: pid() | nil, peer: tuple() | nil, event: atom(), stage: atom(), result: :ok | :error | :pending, reason: term(), previous_state: atom(), state: atom(), procedure: :startdt | :stopdt, timer: :t1 | :t3}`
  - `[:iec60870, :cs101, :link_state]`
    - Measurements: `%{system_time: integer(), retry_count: non_neg_integer()}`
    - Metadata: `%{protocol: :cs101, role: :master | :slave, pid: pid(), address: integer(), previous_state: atom(), link_state: atom(), reason: atom() | nil}`
  ### Transport, Frame Send & Decode Diagnostics:
  - `[:iec60870, :cs101, :transport]`
    - Measurements: `%{system_time: integer()}` (plus `duration: integer()` on open, `byte_size: non_neg_integer()` on I/O error)
    - Metadata: `%{protocol: :cs101, transport: module() | :uart, stage: :open | :close | :attach | :io_error, result: :ok | :error, reason: term()}`
  - `[:iec60870, :cs104, :frame_send]` & `[:iec60870, :cs101, :frame_send]`
    - Measurements: `%{duration: integer(), byte_count: non_neg_integer()}`
    - Metadata: `%{protocol: :cs104 | :cs101, role: atom(), direction: :sent, pid: pid(), frame_type: atom(), result: :ok | :error, reason: term()}`
  - `[:iec60870, :cs104, :decode_error]` & `[:iec60870, :cs101, :decode_error]`
    - Measurements: `%{count: 1, byte_count: non_neg_integer()}`
    - Metadata: `%{protocol: :cs104 | :cs101, role: atom(), direction: :received, pid: pid(), stage: :frame_decode | :asdu_decode, reason: term()}`

  ### Window, Timer & Queue Diagnostics:
  - `[:iec60870, :cs104, :window]`
    - Measurements: `%{unacked_count: non_neg_integer(), window_limit: pos_integer()}` (plus `released_count` on recovery)
    - Metadata: `%{protocol: :cs104, role: :client | :server, pid: pid(), peer: tuple() | nil, event: :window_full | :window_recovered | :window_rejected}`
  - `[:iec60870, :cs104, :timer]` & `[:iec60870, :cs101, :timer]`
    - Measurements: `%{system_time: integer()}` (plus `retry_count` on CS101)
    - Metadata: `%{protocol: :cs104 | :cs101, role: atom(), pid: pid(), timer: atom(), reason: term(), action: atom()}`
  - `[:iec60870, :cs104, :queue]` & `[:iec60870, :cs101, :queue]`
    - Measurements: `%{queue_size: non_neg_integer()}` (plus `dropped_count: 1` on overflow)
    - Metadata: `%{protocol: :cs104 | :cs101, role: atom(), queue: atom(), event: :overflow_drop | :queue_full}`

  ### File Transfer Events:
  - `[:iec60870, :file_service, :transfer]`
    - Measurements: `%{system_time: integer()}`
    - Metadata: `%{role: :client | :server, action: atom(), filename: String.t() | nil, status: :started | :progress | :completed | :failed | :aborted}`
  """

  @context_key :iec60870_telemetry_context

  @doc """
  Normalizes an optional caller-supplied `telemetry_context` map to flat scalar values.
  """
  @spec normalize_context(term()) :: map()
  def normalize_context(ctx) when is_map(ctx) and not is_struct(ctx) do
    for {k, v} <- ctx,
        is_atom(k) or is_binary(k),
        is_binary(v) or is_atom(v) or is_number(v) or is_boolean(v),
        into: %{} do
      {k, v}
    end
  end

  def normalize_context(_), do: %{}

  @doc """
  Stores normalized `telemetry_context` in the current process for automatic
  merging underneath library-owned metadata in `execute/3`.
  """
  @spec put_context(term()) :: map()
  def put_context(ctx) do
    normalized = normalize_context(ctx)

    if map_size(normalized) == 0 do
      Process.delete(@context_key)
    else
      Process.put(@context_key, normalized)
    end

    normalized
  end

  @doc """
  Returns the current process's `telemetry_context` map (default `%{}`).
  """
  @spec get_context() :: map()
  def get_context, do: Process.get(@context_key, %{})

  @doc """
  Merges `context` underneath `metadata` so native library fields cannot be overwritten.
  """
  @spec merge_context(map() | nil, map()) :: map()
  def merge_context(nil, metadata), do: metadata

  def merge_context(context, metadata) when is_map(context) and map_size(context) == 0,
    do: metadata

  def merge_context(context, metadata) when is_map(context) and is_map(metadata),
    do: Map.merge(context, metadata)

  def merge_context(_, metadata), do: metadata

  @doc """
  Executes a telemetry event safely.
  """
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event_name, measurements \\ %{}, metadata \\ %{}) when is_list(event_name) do
    if Code.ensure_loaded?(:telemetry) do
      merged = merge_context(Process.get(@context_key), metadata)
      apply(:telemetry, :execute, [event_name, measurements, merged])
    else
      :ok
    end
  end

  @doc "Enables or disables raw frame telemetry for this library at runtime (default: false)."
  def set_raw_frame(enabled) when is_boolean(enabled) do
    :persistent_term.put({__MODULE__, :raw_frame}, enabled)
  end

  @doc "Enables raw frame telemetry while the given local capture process is alive."
  def set_raw_frame_owner(owner) when is_pid(owner) and node(owner) == node() do
    :persistent_term.put({__MODULE__, :raw_frame_owner}, owner)
  end

  def set_raw_frame_owner(nil) do
    :persistent_term.erase({__MODULE__, :raw_frame_owner})
    :ok
  end

  @doc false
  def raw_frame_enabled? do
    :persistent_term.get({__MODULE__, :raw_frame}, false) or
      case :persistent_term.get({__MODULE__, :raw_frame_owner}, nil) do
        nil -> false
        pid -> Process.alive?(pid)
      end
  end

  @doc false
  def raw_frame(protocol, direction, transport, bytes) do
    if raw_frame_enabled?() do
      event = [:iec60870, protocol, :raw_message]
      measurements = %{byte_size: byte_size(bytes)}

      metadata = %{
        direction: direction,
        transport: transport,
        bytes: bytes,
        redacted?: false,
        summary: nil
      }

      execute(event, measurements, Map.put(metadata, :pid, self()))
    end

    :ok
  end
end
