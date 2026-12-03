module Garnet::AudioEdit
  # A frame range `[start, end)`.
  record FrameRange, start : Int32, end : Int32 do
    include JSON::Serializable

    def length : Int32
      @end - @start
    end
  end

  # Measurements and detectors over a `SampleBuffer`.
  module Analysis
    # Whether to accept either sign change, or only rising (- to +) or
    # falling (+ to -) ones.
    enum Crossing
      Either
      Rising
      Falling
    end

    # The zero crossing nearest *frame* within ±*window* frames, measured
    # on the channel mix (or one *channel*). A crossing between frames
    # `i - 1` and `i` is reported as whichever of the two is closer to
    # zero, so splicing there leaves the smallest step. Exact zeros count.
    # Returns *frame* (clamped) when there is no crossing in the window.
    def self.nearest_zero_crossing(buffer : SampleBuffer, frame : Int32, window : Int32 = 2048,
                                   channel : Int32? = nil, crossing : Crossing = Crossing::Either) : Int32
      return 0 if buffer.empty?
      frame = frame.clamp(0, buffer.frames - 1)
      first = {frame - window, 0}.max
      last = {frame + window, buffer.frames - 1}.min
      samples = channel ? buffer.read_channel(channel, first, last - first + 1) : buffer.read_mono(first, last - first + 1)
      best = nil
      best_distance = Int32::MAX
      (1...samples.size).each do |index|
        a = samples[index - 1]
        b = samples[index]
        next unless crosses?(a, b, crossing)
        candidate = first + (a.abs < b.abs ? index - 1 : index)
        distance = (candidate - frame).abs
        if distance < best_distance
          best = candidate
          best_distance = distance
        end
      end
      best || frame
    end

    private def self.crosses?(a : Float32, b : Float32, crossing : Crossing) : Bool
      return true if b == 0_f32 && !crossing.falling?
      case crossing
      in .either?  then (a < 0_f32 && b > 0_f32) || (a > 0_f32 && b < 0_f32)
      in .rising?  then a < 0_f32 && b >= 0_f32
      in .falling? then a > 0_f32 && b <= 0_f32
      end
    end

    # Ranges at least *min_seconds* long whose RMS (all channels, in
    # *window_ms* windows) stays below *threshold_db* dBFS.
    def self.silences(buffer : SampleBuffer, threshold_db : Float64 = -50.0, min_seconds : Float64 = 0.1,
                      window_ms : Float64 = 10.0) : Array(FrameRange)
      window = {(buffer.sample_rate * window_ms * 0.001).round.to_i, 1}.max
      threshold = AudioEdit.db_to_gain(threshold_db)
      min_frames = (buffer.sample_rate * min_seconds).round.to_i
      ranges = [] of FrameRange
      quiet_start = nil
      start = 0
      while start < buffer.frames
        count = {window, buffer.frames - start}.min
        squares = 0.0
        buffer.channels.times { |channel| squares += buffer.stats(channel, start, count).sum_squares }
        rms = ::Math.sqrt(squares / (count * buffer.channels))
        if rms < threshold
          quiet_start ||= start
        elsif qs = quiet_start
          ranges << FrameRange.new(qs, start) if start - qs >= min_frames
          quiet_start = nil
        end
        start += count
      end
      if (qs = quiet_start) && buffer.frames - qs >= min_frames
        ranges << FrameRange.new(qs, buffer.frames)
      end
      ranges
    end

    # The range left after trimming silence (as in `silences`) from both
    # ends, padded by *pad_seconds*. An all-silent buffer gives an empty
    # range at 0.
    def self.audible_range(buffer : SampleBuffer, threshold_db : Float64 = -50.0, pad_seconds : Float64 = 0.0) : FrameRange
      threshold = AudioEdit.db_to_gain(threshold_db).to_f32
      first = -1
      last = -1
      buffer.each_chunk do |chunk, chunk_start|
        (chunk.size // buffer.channels).times do |local|
          loud = false
          buffer.channels.times { |channel| loud ||= chunk[local * buffer.channels + channel].abs >= threshold }
          if loud
            first = chunk_start + local if first < 0
            last = chunk_start + local
          end
        end
      end
      return FrameRange.new(0, 0) if first < 0
      pad = (buffer.sample_rate * pad_seconds).round.to_i
      FrameRange.new({first - pad, 0}.max, {last + 1 + pad, buffer.frames}.min)
    end

    # Frames where new sounds start (hits, notes, syllables), for slicing
    # long recordings.
    #
    # Uses spectral flux: the summed increase in log magnitude between
    # successive Hann-windowed FFT frames (*fft_size*, hop *hop*) of the
    # channel mix. A frame is an onset when its flux is a local maximum
    # above `median of the surrounding 0.5 s × multiplier + delta`, and at
    # least *min_gap_seconds* after the previous onset. Raise *delta* or
    # *multiplier* for fewer, stronger onsets. Each onset is reported at
    # the center of the FFT frame where the flux peaks, which lands within
    # about a quarter window before the attack, so a slice cut there keeps
    # the whole transient.
    def self.onsets(buffer : SampleBuffer, fft_size : Int32 = 1024, hop : Int32 = 256,
                    multiplier : Float64 = 1.5, delta : Float64 = 0.05, min_gap_seconds : Float64 = 0.05) : Array(Int32)
      return [] of Int32 if buffer.frames < fft_size
      flux = spectral_flux(buffer.read_mono, fft_size, hop)
      return [] of Int32 if flux.empty?
      peak = flux.max
      return [] of Int32 if peak <= 0.0
      flux.map! { |value| value / peak }
      radius = {(buffer.sample_rate * 0.25 / hop).round.to_i, 1}.max
      min_gap = (buffer.sample_rate * min_gap_seconds).round.to_i
      onsets = [] of Int32
      flux.each_with_index do |value, index|
        next if index == 0
        previous = flux[index - 1]
        following = index + 1 < flux.size ? flux[index + 1] : 0.0
        next unless value > previous && value >= following
        window = flux[{index - radius, 0}.max..{index + radius, flux.size - 1}.min].sort
        median = window[window.size // 2]
        next unless value > median * multiplier + delta
        frame = {index * hop + fft_size // 2, buffer.frames - 1}.min
        next if (last = onsets.last?) && frame - last < min_gap
        onsets << frame
      end
      onsets
    end

    # Flux value `i` measures the rise from FFT frame `i - 1` to `i`
    # (frame `i` starts at sample `i * hop`, zero-padded at the end).
    def self.spectral_flux(mono : Slice(Float32), fft_size : Int32, hop : Int32) : Array(Float64)
      fft = FFT.new(fft_size)
      window = Window.hann(fft_size)
      bins = fft_size // 2 + 1
      previous = Slice(Float64).new(bins, 0.0)
      current = Slice(Float64).new(bins, 0.0)
      re = Slice(Float64).new(fft_size)
      im = Slice(Float64).new(fft_size)
      frames = (mono.size - fft_size) // hop + 1
      flux = Array(Float64).new(frames, 0.0)
      frames.times do |frame|
        start = frame * hop
        fft_size.times do |index|
          re[index] = mono[start + index].to_f64 * window[index]
          im[index] = 0.0
        end
        fft.forward(re, im)
        sum = 0.0
        bins.times do |bin|
          current[bin] = ::Math.log(1.0 + 100.0 * ::Math.sqrt(re[bin] ** 2 + im[bin] ** 2))
          rise = current[bin] - previous[bin]
          sum += rise if rise > 0.0
        end
        flux[frame] = frame == 0 ? 0.0 : sum
        previous, current = current, previous
      end
      flux
    end

    # Peak, RMS and DC offset per channel, plus duration.
    record ChannelStats, peak_db : Float64, rms_db : Float64, dc_offset : Float64

    def self.channel_stats(buffer : SampleBuffer) : Array(ChannelStats)
      Array.new(buffer.channels) do |channel|
        stats = buffer.stats(channel)
        sum = 0.0
        buffer.each_chunk do |chunk, _first|
          index = channel
          while index < chunk.size
            sum += chunk[index]
            index += buffer.channels
          end
        end
        ChannelStats.new(AudioEdit.gain_to_db(stats.peak.to_f64), AudioEdit.gain_to_db(stats.rms),
          buffer.empty? ? 0.0 : sum / buffer.frames)
      end
    end
  end
end
