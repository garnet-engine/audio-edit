module Garnet::AudioEdit
  # Time stretching that keeps pitch, by waveform-similarity overlap-add
  # (WSOLA).
  #
  # Output is built from 40 ms Hann-windowed grains at a fixed 50 % output
  # overlap. Each grain is read near its ideal input position, shifted by
  # up to ±10 ms to the offset whose waveform best continues the previous
  # grain (normalized cross-correlation on the channel mix, coarse search
  # then refinement). Every channel uses the same offsets, so stereo images
  # stay intact.
  #
  # Quality: clean on speech, single voices and sustained tones for ratios
  # between about 0.5 and 2. Sharp transients can double or soften,
  # polyphonic material can warble slightly, and very low notes (periods
  # longer than the search window) can lose phase coherence. It is the
  # "simple version first" the Sound Lab plan asks for; a phase vocoder
  # with transient handling is a later upgrade behind the same op.
  module Wsola
    MIN_RATIO = 0.25
    MAX_RATIO =  4.0

    # Stretches interleaved *input* to `frames * ratio` frames.
    def self.stretch(input : Slice(Float32), channels : Int32, sample_rate : Int32, ratio : Float64,
                     output_frames : Int32? = nil) : Slice(Float32)
      unless ratio.finite? && MIN_RATIO <= ratio <= MAX_RATIO
        raise ArgumentError.new("Stretch ratio must be within #{MIN_RATIO} and #{MAX_RATIO}")
      end
      in_frames = input.size // channels
      out_frames = output_frames || (in_frames * ratio).round.to_i
      output = Slice(Float32).new(out_frames * channels)
      return output if in_frames == 0 || out_frames == 0
      grain = {(sample_rate * 0.04).round.to_i // 2 * 2, 64}.max
      hop_out = grain // 2
      hop_in = hop_out / ratio
      tolerance = {(sample_rate * 0.01).round.to_i, 1}.max
      window = Window.hann(grain)
      mono = Slice(Float32).new(in_frames) do |frame|
        sum = 0_f32
        channels.times { |channel| sum += input[frame * channels + channel] }
        sum / channels
      end
      weights = Slice(Float64).new(out_frames, 0.0)
      accum = Slice(Float64).new(out_frames * channels, 0.0)
      previous = 0
      index = 0
      loop do
        out_start = index * hop_out
        break if out_start >= out_frames
        ideal = (index * hop_in).round.to_i
        position = index == 0 ? 0 : best_offset(mono, previous + hop_out, ideal, tolerance, hop_out)
        grain.times do |offset|
          out_frame = out_start + offset
          break if out_frame >= out_frames
          in_frame = position + offset
          w = window[offset]
          weights[out_frame] += w
          next unless 0 <= in_frame < in_frames
          channels.times do |channel|
            accum[out_frame * channels + channel] += input[in_frame * channels + channel].to_f64 * w
          end
        end
        previous = position
        index += 1
      end
      out_frames.times do |frame|
        weight = weights[frame]
        next if weight < 1e-9
        channels.times do |channel|
          output[frame * channels + channel] = (accum[frame * channels + channel] / weight).to_f32
        end
      end
      output
    end

    # Finds the input position within ±*tolerance* of *ideal* whose next
    # *length* samples best match the natural continuation at *target*.
    private def self.best_offset(mono : Slice(Float32), target : Int32, ideal : Int32, tolerance : Int32, length : Int32) : Int32
      best = ideal
      best_score = -Float64::INFINITY
      coarse = {tolerance // 16, 1}.max
      offset = -tolerance
      while offset <= tolerance
        score = similarity(mono, target, ideal + offset, length)
        if score > best_score
          best_score = score
          best = ideal + offset
        end
        offset += coarse
      end
      center = best
      (-coarse + 1..coarse - 1).each do |delta|
        candidate = center + delta
        next if (candidate - ideal).abs > tolerance
        score = similarity(mono, target, candidate, length)
        if score > best_score
          best_score = score
          best = candidate
        end
      end
      best
    end

    private def self.similarity(mono : Slice(Float32), a : Int32, b : Int32, length : Int32) : Float64
      dot = 0.0
      energy_a = 0.0
      energy_b = 0.0
      size = mono.size
      index = 0
      while index < length
        ia = a + index
        ib = b + index
        sa = 0 <= ia < size ? mono[ia].to_f64 : 0.0
        sb = 0 <= ib < size ? mono[ib].to_f64 : 0.0
        dot += sa * sb
        energy_a += sa * sa
        energy_b += sb * sb
        index += 2
      end
      norm = ::Math.sqrt(energy_a * energy_b)
      norm < 1e-12 ? (b < 0 ? -1.0 : 0.0) : dot / norm
    end
  end
end
