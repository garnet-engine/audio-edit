module Garnet::AudioEdit
  # Band-limited sample-rate conversion by Kaiser-windowed sinc
  # interpolation.
  #
  # The kernel is tabulated once per quality and cutoff and read with
  # linear interpolation between table points, so any ratio works (not only
  # rational ones) and the output is deterministic. When downsampling the
  # cutoff drops to the output Nyquist, so content above it is filtered
  # instead of aliasing.
  #
  # | Quality | Zero crossings | Kaiser β | Passband edge | Stopband |
  # | --- | --- | --- | --- | --- |
  # | `Fast` | 8 | 6.0 | 0.90 × Nyquist | ≈ -60 dB |
  # | `Good` | 32 | 8.6 | 0.95 × Nyquist | ≈ -90 dB |
  # | `Best` | 64 | 10.0 | 0.97 × Nyquist | ≈ -100 dB |
  class Resampler
    enum Quality
      Fast
      Good
      Best

      def zero_crossings : Int32
        case self
        in .fast? then 8
        in .good? then 32
        in .best? then 64
        end
      end

      def beta : Float64
        case self
        in .fast? then 6.0
        in .good? then 8.6
        in .best? then 10.0
        end
      end

      def rolloff : Float64
        case self
        in .fast? then 0.90
        in .good? then 0.95
        in .best? then 0.97
        end
      end

      def self.from_json_name(name : String) : Quality
        values.find { |quality| quality.to_s.downcase == name } ||
          raise Error.new("Unknown resample quality #{name.inspect} (expected fast, good, best)", "invalid_value")
      end
    end

    TABLE_STEPS = 512

    getter quality : Quality
    getter ratio : Float64
    @cutoff : Float64
    @half_width : Float64
    @table : Slice(Float64)

    # *ratio* is output frames per input frame (`out_rate / in_rate`).
    def initialize(@ratio : Float64, @quality : Quality = Quality::Good)
      raise ArgumentError.new("Resample ratio must be within 1/256 and 256") unless @ratio.finite? && 1.0 / 256 <= @ratio <= 256.0
      @cutoff = {1.0, @ratio}.min * @quality.rolloff
      zeros = @quality.zero_crossings
      # Kernel support in input samples: `zeros` zero crossings of a sinc
      # scaled by the cutoff.
      @half_width = zeros / @cutoff
      count = zeros * TABLE_STEPS + 2
      beta = @quality.beta
      @table = Slice(Float64).new(count) do |index|
        x = index.to_f64 / TABLE_STEPS # in zero-crossing units
        value = x == 0.0 ? 1.0 : ::Math.sin(::Math::PI * x) / (::Math::PI * x)
        value * Window.kaiser(x / zeros, beta)
      end
    end

    # Resamples interleaved *input* with *channels* channels. The output
    # has `(frames * ratio).round` frames unless *output_frames* is given.
    def process(input : Slice(Float32), channels : Int32, output_frames : Int32? = nil) : Slice(Float32)
      in_frames = input.size // channels
      out_frames = output_frames || (in_frames * @ratio).round.to_i
      output = Slice(Float32).new(out_frames * channels)
      return output if in_frames == 0
      step = 1.0 / @ratio
      zeros = @quality.zero_crossings
      out_frames.times do |out_frame|
        center = out_frame * step
        first = {(center - @half_width).ceil.to_i, 0}.max
        last = {(center + @half_width).floor.to_i, in_frames - 1}.min
        next if first > last
        channels.times do |channel|
          sum = 0.0
          (first..last).each do |frame|
            sum += input[frame * channels + channel].to_f64 * kernel((center - frame).abs * @cutoff, zeros)
          end
          output[out_frame * channels + channel] = (sum * @cutoff).to_f32
        end
      end
      output
    end

    # Converts *buffer* to *rate*.
    def self.convert(buffer : SampleBuffer, rate : Int32, quality : Quality = Quality::Good) : SampleBuffer
      AudioEdit.check_format(buffer.channels, rate)
      return buffer if rate == buffer.sample_rate
      resampler = new(rate / buffer.sample_rate, quality)
      out_frames = (buffer.frames.to_i64 * rate / buffer.sample_rate).round.to_i
      SampleBuffer.from_interleaved(resampler.process(buffer.read, buffer.channels, out_frames), buffer.channels, rate)
    end

    private def kernel(x : Float64, zeros : Int32) : Float64
      return 0.0 if x >= zeros
      position = x * TABLE_STEPS
      index = position.to_i
      fraction = position - index
      @table[index] + (@table[index + 1] - @table[index]) * fraction
    end
  end
end
