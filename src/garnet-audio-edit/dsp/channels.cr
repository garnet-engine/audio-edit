module Garnet::AudioEdit
  # Channel-count conversion by a gain matrix (`matrix[out][in]`).
  module ChannelMap
    # The default matrix from *from* to *to* channels:
    #
    # - to mono: the average of every input channel;
    # - from mono: the input copied to every output;
    # - otherwise: matching channels pass through, extra outputs are
    #   silent, and extra inputs fold into outputs round-robin at a gain
    #   that keeps the sum from clipping.
    def self.default_matrix(from : Int32, to : Int32) : Array(Array(Float64))
      matrix = Array.new(to) { Array.new(from, 0.0) }
      if to == 1
        from.times { |input| matrix[0][input] = 1.0 / from }
      elsif from == 1
        to.times { |output| matrix[output][0] = 1.0 }
      else
        from.times { |input| matrix[input % to][input] = 1.0 }
        if from > to
          to.times do |output|
            sources = matrix[output].count { |gain| gain > 0.0 }
            matrix[output].map! { |gain| gain / sources }
          end
        end
      end
      matrix
    end

    # Converts *buffer* to *channels* channels using *matrix* (or the default).
    def self.convert(buffer : SampleBuffer, channels : Int32, matrix : Array(Array(Float64))? = nil) : SampleBuffer
      AudioEdit.check_format(channels, buffer.sample_rate)
      return buffer if channels == buffer.channels && matrix.nil?
      matrix ||= default_matrix(buffer.channels, channels)
      unless matrix.size == channels && matrix.all? { |row| row.size == buffer.channels && row.all?(&.finite?) }
        raise Error.new("Channel matrix must be #{channels} rows of #{buffer.channels} finite gains", "invalid_value")
      end
      from = buffer.channels
      input = buffer.read
      frames = buffer.frames
      output = Slice(Float32).new(frames * channels)
      frames.times do |frame|
        channels.times do |out_channel|
          row = matrix[out_channel]
          sum = 0.0
          from.times { |in_channel| sum += row[in_channel] * input[frame * from + in_channel] }
          output[frame * channels + out_channel] = sum.to_f32
        end
      end
      SampleBuffer.from_interleaved(output, channels, buffer.sample_rate)
    end
  end
end
