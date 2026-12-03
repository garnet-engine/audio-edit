module Garnet::AudioEdit
  # Loudness and peak measurements of a buffer (ITU-R BS.1770-4, EBU R128).
  #
  # Loudness values are in LUFS (LU for `range`) and peaks in dBFS / dBTP.
  # Silence and buffers too short to fill one gating block report
  # `-Float64::INFINITY`.
  record LoudnessReport,
    integrated : Float64,
    momentary_max : Float64,
    short_term_max : Float64,
    range : Float64,
    sample_peak_db : Float64,
    true_peak_db : Float64,
    short_term : Array(Float64) do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        {"integrated_lufs" => integrated, "momentary_max_lufs" => momentary_max,
         "short_term_max_lufs" => short_term_max, "loudness_range_lu" => range,
         "sample_peak_dbfs" => sample_peak_db, "true_peak_dbtp" => true_peak_db}.each do |key, value|
          json.field key do
            value.finite? ? json.number(value.round(3)) : json.null
          end
        end
      end
    end
  end

  # BS.1770-4 loudness meter with EBU R128 gating.
  #
  # Audio is K-weighted (a high-shelf pre-filter and the RLB high-pass, with
  # coefficients derived for any sample rate), measured as mean square in
  # 100 ms segments, and combined into 400 ms momentary blocks (75 %
  # overlap) and 3 s short-term windows. Integrated loudness gates blocks
  # absolutely at -70 LUFS and relatively at -10 LU below the ungated mean;
  # loudness range (EBU Tech 3342) is the 10th-to-95th percentile spread of
  # short-term values after a -70 LUFS absolute and -20 LU relative gate.
  #
  # Channel weights default to 1.0, except a 6-channel buffer, which is
  # taken as 5.1 (L R C LFE Ls Rs: the LFE is ignored and surrounds weigh
  # 1.41).
  module Loudness
    ABSOLUTE_GATE      = -70.0
    RELATIVE_GATE      = -10.0
    RANGE_GATE         = -20.0
    SEGMENT_SECONDS    =   0.1
    MOMENTARY_SEGMENTS =     4
    SHORT_SEGMENTS     =    30

    def self.default_weights(channels : Int32) : Array(Float64)
      if channels == 6
        [1.0, 1.0, 1.0, 0.0, 1.41, 1.41]
      else
        Array.new(channels, 1.0)
      end
    end

    # Measures everything in `LoudnessReport`.
    def self.measure(buffer : SampleBuffer, weights : Array(Float64) = default_weights(buffer.channels)) : LoudnessReport
      segments = segment_energies(buffer, weights)
      momentary = window_loudness(segments, MOMENTARY_SEGMENTS)
      short = window_loudness(segments, SHORT_SEGMENTS)
      LoudnessReport.new(
        integrated: gated(segments),
        momentary_max: momentary.max? || -Float64::INFINITY,
        short_term_max: short.max? || -Float64::INFINITY,
        range: loudness_range(short),
        sample_peak_db: AudioEdit.gain_to_db(buffer.peak.to_f64),
        true_peak_db: AudioEdit.gain_to_db(TruePeak.measure(buffer)),
        short_term: short)
    end

    # Integrated (gated) loudness in LUFS.
    def self.integrated(buffer : SampleBuffer, weights : Array(Float64) = default_weights(buffer.channels)) : Float64
      gated(segment_energies(buffer, weights))
    end

    # The K-weighting biquads for *rate*: `{b0, b1, b2, a1, a2}` for the
    # high-shelf stage, then the high-pass stage.
    def self.k_weighting(rate : Int32) : {Array(Float64), Array(Float64)}
      f0 = 1681.974450955533
      gain = 3.999843853973347
      q = 0.7071752369554196
      k = ::Math.tan(::Math::PI * f0 / rate)
      vh = 10.0 ** (gain / 20.0)
      vb = vh ** 0.4996667741545416
      a0 = 1.0 + k / q + k * k
      shelf = [(vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
               2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0]
      f0 = 38.13547087602444
      q = 0.5003270373238773
      k = ::Math.tan(::Math::PI * f0 / rate)
      a0 = 1.0 + k / q + k * k
      highpass = [1.0, -2.0, 1.0, 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0]
      {shelf, highpass}
    end

    # Weighted K-filtered energy (sum of squares over channels) of each
    # complete 100 ms segment, divided by the segment length.
    def self.segment_energies(buffer : SampleBuffer, weights : Array(Float64)) : Array(Float64)
      channels = buffer.channels
      raise ArgumentError.new("Expected #{channels} channel weights") unless weights.size == channels
      segment = (buffer.sample_rate * SEGMENT_SECONDS).round.to_i
      count = buffer.frames // segment
      energies = Array(Float64).new(count, 0.0)
      shelf, highpass = k_weighting(buffer.sample_rate)
      state = Array.new(channels) { Slice(Float64).new(4, 0.0) }
      frame = 0
      buffer.each_chunk do |chunk, _first|
        (chunk.size // channels).times do |local|
          index = frame // segment
          if index < count
            channels.times do |channel|
              weight = weights[channel]
              next if weight == 0.0
              z = state[channel]
              x = chunk[local * channels + channel].to_f64
              # Transposed direct form II, two stages.
              y = shelf[0] * x + z[0]
              z[0] = shelf[1] * x - shelf[3] * y + z[1]
              z[1] = shelf[2] * x - shelf[4] * y
              filtered = highpass[0] * y + z[2]
              z[2] = highpass[1] * y - highpass[3] * filtered + z[3]
              z[3] = highpass[2] * y - highpass[4] * filtered
              energies[index] += weight * filtered * filtered
            end
          end
          frame += 1
        end
      end
      energies.map! { |energy| energy / segment }
      energies
    end

    def self.to_lufs(energy : Float64) : Float64
      energy <= 0.0 ? -Float64::INFINITY : -0.691 + 10.0 * ::Math.log10(energy)
    end

    # Mean energy of each sliding window of *size* segments (step 1 segment).
    def self.window_energies(segments : Array(Float64), size : Int32) : Array(Float64)
      return [] of Float64 if segments.size < size
      Array(Float64).new(segments.size - size + 1) { |index| segments[index, size].sum / size }
    end

    def self.window_loudness(segments : Array(Float64), size : Int32) : Array(Float64)
      window_energies(segments, size).map { |energy| to_lufs(energy) }
    end

    private def self.gated(segments : Array(Float64)) : Float64
      blocks = window_energies(segments, MOMENTARY_SEGMENTS).select { |energy| to_lufs(energy) > ABSOLUTE_GATE }
      return -Float64::INFINITY if blocks.empty?
      relative = to_lufs(blocks.sum / blocks.size) + RELATIVE_GATE
      kept = blocks.select { |energy| to_lufs(energy) > relative }
      return -Float64::INFINITY if kept.empty?
      to_lufs(kept.sum / kept.size)
    end

    private def self.loudness_range(short : Array(Float64)) : Float64
      values = short.select { |value| value > ABSOLUTE_GATE }
      return 0.0 if values.empty?
      mean_energy = values.sum { |value| 10.0 ** ((value + 0.691) / 10.0) } / values.size
      relative = to_lufs(mean_energy) + RANGE_GATE
      values = values.select { |value| value > relative }.sort!
      return 0.0 if values.size < 2
      percentile(values, 0.95) - percentile(values, 0.10)
    end

    private def self.percentile(sorted : Array(Float64), fraction : Float64) : Float64
      position = fraction * (sorted.size - 1)
      low = position.floor.to_i
      high = {low + 1, sorted.size - 1}.min
      sorted[low] + (sorted[high] - sorted[low]) * (position - low)
    end
  end

  # Inter-sample ("true") peak by oversampling with a Kaiser-windowed sinc
  # interpolator: 4× below 96 kHz, 2× below 192 kHz, otherwise the sample
  # peak (BS.1770-4 Annex 2 procedure, with a 32-tap-per-phase filter).
  module TruePeak
    TAPS = 32

    def self.factor(rate : Int32) : Int32
      rate < 96_000 ? 4 : (rate < 192_000 ? 2 : 1)
    end

    # The largest absolute value of the oversampled signal (linear).
    def self.measure(buffer : SampleBuffer) : Float64
      peak = buffer.peak.to_f64
      factor = factor(buffer.sample_rate)
      return peak if factor == 1 || buffer.empty?
      phases = Array.new(factor - 1) do |phase|
        offset = (phase + 1).to_f64 / factor
        Slice(Float64).new(TAPS) do |tap|
          # Tap *tap* weighs input sample `n - TAPS/2 + 1 + tap` for the
          # point `n + offset`.
          x = offset + TAPS // 2 - 1 - tap
          sinc = ::Math.sin(::Math::PI * x * 0.95) / (::Math::PI * x) # 0.95 × Nyquist cutoff
          sinc * Window.kaiser(x / (TAPS // 2), 8.0)
        end
      end
      channels = buffer.channels
      channels.times do |channel|
        samples = buffer.read_channel(channel)
        size = samples.size
        size.times do |position|
          phases.each do |taps|
            sum = 0.0
            TAPS.times do |tap|
              index = position - TAPS // 2 + 1 + tap
              sum += samples[index].to_f64 * taps[tap] if 0 <= index < size
            end
            peak = sum.abs if sum.abs > peak
          end
        end
      end
      peak
    end
  end
end
