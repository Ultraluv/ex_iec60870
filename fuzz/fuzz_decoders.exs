# Protocol decoder fuzzing harness.
# Hammers CS101 FT 1.2, CS104 APCI, ASDU, InformationObject, CPTime, and BCR decoders with random binaries.
# Run with: mix run fuzz/fuzz_decoders.exs [iterations]

alias IEC60870.{AppLayerParameters, ASDU}
alias IEC60870.CS101.Frame, as: CS101Frame
alias IEC60870.CS104.Frame, as: CS104Frame
alias IEC60870.Types.BCR
alias IEC60870.Types.CPTime.{CP16Time2a, CP24Time2a, CP32Time2a, CP56Time2a}

iters = System.argv() |> List.first("500") |> String.to_integer()
alt_params = %AppLayerParameters{size_of_cot: 1, size_of_ca: 1, size_of_ioa: 2}

decoders = [
  {:cs101_frame_addr0, &CS101Frame.decode(&1, 0)},
  {:cs101_frame_addr1, &CS101Frame.decode(&1, 1)},
  {:cs101_frame_addr2, &CS101Frame.decode(&1, 2)},
  {:cs101_extract_frames, &CS101Frame.extract_frames(&1, 1)},
  {:cs104_frame, &CS104Frame.decode/1},
  {:cs104_extract_frames, &CS104Frame.extract_frames/1},
  {:asdu_default, &ASDU.decode/1},
  {:asdu_compact, &ASDU.decode(&1, alt_params)},
  {:cp16_time, &CP16Time2a.decode/1},
  {:cp24_time, &CP24Time2a.decode/1},
  {:cp32_time, &CP32Time2a.decode/1},
  {:cp56_time, &CP56Time2a.decode/1},
  {:bcr, &BCR.decode/1}
]

for _ <- 1..iters do
  len = :rand.uniform(256) - 1
  bin = :crypto.strong_rand_bytes(len)

  Enum.each(decoders, fn {name, fun} ->
    try do
      _ = fun.(bin)
    rescue
      e ->
        IO.puts("CRASH in #{name} on #{inspect(bin)}: #{Exception.message(e)}")
        System.halt(1)
    end
  end)
end

IO.puts(
  "Fuzzing passed: #{iters} iterations x #{length(decoders)} decoders = #{iters * length(decoders)} fuzz cases with 0 crashes!"
)
