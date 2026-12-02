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
    - Metadata: `%{pid: pid(), direction: :sent | :received, bytes: binary()}`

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

  @doc """
  Executes a telemetry event safely.
  """
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event_name, measurements \\ %{}, metadata \\ %{}) when is_list(event_name) do
    if Code.ensure_loaded?(:telemetry) do
      apply(:telemetry, :execute, [event_name, measurements, metadata])
    else
      :ok
    end
  end
end
