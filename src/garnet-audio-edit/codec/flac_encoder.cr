module Garnet::AudioEdit
  # Pure-Crystal FLAC (RFC 9639) encoder.
  #
  # Each fixed-size block (4096 frames by default) picks the smallest of
  # independent, left/side, right/side and mid/side stereo coding, and each
  # subframe the smallest of constant, verbatim, fixed predictors (orders
  # 0-4) and quantized LPC (orders 1 to `max_lpc_order`, Tukey-windowed
  # autocorrelation and Levinson-Durbin). Residuals use partitioned Rice
  # coding with the partition order and per-partition parameters chosen by
  # exact bit counts, and wasted low bits are shifted out. STREAMINFO
  # carries the true frame-size bounds and the MD5 of the samples, so
  # `flac -t` verifies the output.
  #
  # Float samples are quantized with `Pcm.quantize` to *bits* (8 to 24), so
  # decoding gives back exactly those integers.
  module Flac
    record Options, bits : Int32 = 24, block_size : Int32 = BLOCK_FRAMES, max_lpc_order : Int32 = 8,
      max_partition_order : Int32 = 8

    # The frame-header code for *rate*, or 0 (read STREAMINFO) for other rates.
    def self.sample_rate_code(rate : Int32) : Int32
      case rate
      when  88_200 then 1
      when 176_400 then 2
      when 192_000 then 3
      when   8_000 then 4
      when  16_000 then 5
      when  22_050 then 6
      when  24_000 then 7
      when  32_000 then 8
      when  44_100 then 9
      when  48_000 then 10
      when  96_000 then 11
      else              0
      end
    end

    # The frame-header code for *bits*, or 0 (read STREAMINFO).
    def self.sample_size_code(bits : Int32) : Int32
      case bits
      when  8 then 1
      when 12 then 2
      when 16 then 4
      when 20 then 5
      when 24 then 6
      when 32 then 7
      else         0
      end
    end

    # The fixed-predictor coefficients of *order* (0 to 4).
    def self.fixed_coefficients(order : Int32) : Array(Int64)
      case order
      when 0 then [] of Int64
      when 1 then [1_i64]
      when 2 then [2_i64, -1_i64]
      when 3 then [3_i64, -3_i64, 1_i64]
      else        [4_i64, -6_i64, 4_i64, -1_i64]
      end
    end

    def self.encode(buffer : SampleBuffer, options : Options = Options.new) : Bytes
      io = IO::Memory.new
      write(io, buffer, options)
      io.to_slice
    end

    def self.encode(buffer : SampleBuffer, bits : Int32) : Bytes
      encode(buffer, Options.new(bits: bits))
    end

    def self.write(io : IO, buffer : SampleBuffer, options : Options = Options.new) : Nil
      bits = options.bits
      raise ArgumentError.new("FLAC bits per sample must be within 8 and 24") unless 8 <= bits <= 24
      raise ArgumentError.new("FLAC supports at most 8 channels") if buffer.channels > 8
      raise ArgumentError.new("FLAC block size must be within 16 and 65535") unless 16 <= options.block_size <= 65_535
      raise ArgumentError.new("FLAC LPC order must be within 0 and 32") unless 0 <= options.max_lpc_order <= 32
      raise ArgumentError.new("FLAC sample rate must be below 1048576 Hz") if buffer.sample_rate >= 1 << 20
      channels = buffer.channels
      md5 = MD5.new
      frames = IO::Memory.new
      min_frame = Int32::MAX
      max_frame = 0
      bytes_per_sample = (bits + 7) // 8
      sample_bytes = Bytes.new(bytes_per_sample)
      encoder = BlockEncoder.new(bits, buffer.sample_rate, channels, options)
      frame_number = 0
      start = 0
      while start < buffer.frames
        count = {options.block_size, buffer.frames - start}.min
        interleaved = buffer.read(start, count)
        planar = Array.new(channels) { Slice(Int64).new(count) }
        count.times do |frame|
          channels.times do |channel|
            value = Pcm.quantize(interleaved[frame * channels + channel], bits)
            planar[channel][frame] = value.to_i64
            bytes_per_sample.times { |byte| sample_bytes[byte] = ((value >> (byte * 8)) & 0xff).to_u8 }
            md5.update(sample_bytes)
          end
        end
        frame = encoder.frame(planar, count, frame_number)
        min_frame = {min_frame, frame.size}.min
        max_frame = {max_frame, frame.size}.max
        frames.write(frame)
        frame_number += 1
        start += count
      end
      min_frame = 0 if frame_number == 0
      io << "fLaC"
      info = BitWriter.new
      info.write(1, 1) # last metadata block
      info.write(0, 7) # STREAMINFO
      info.write(34, 24)
      block = buffer.frames < options.block_size ? {buffer.frames, 16}.max : options.block_size
      info.write(block, 16)
      info.write(block, 16)
      info.write(min_frame, 24)
      info.write(max_frame, 24)
      info.write(buffer.sample_rate, 20)
      info.write(channels - 1, 3)
      info.write(bits - 1, 5)
      info.write((buffer.frames.to_u64 >> 32) & 0xf, 4)
      info.write(buffer.frames.to_u64 & 0xffffffff, 32)
      io.write(info.to_slice)
      io.write(md5.final)
      io.write(frames.to_slice)
    end

    # Encodes the frames of one stream.
    private class BlockEncoder
      def initialize(@bits : Int32, @rate : Int32, @channels : Int32, @options : Options)
      end

      def frame(planar : Array(Slice(Int64)), count : Int32, number : Int32) : Bytes
        assignment, subframes = choose_channels(planar, count)
        writer = BitWriter.new
        writer.write(0xFFF8, 16)
        block_code = count == 4096 ? 12 : (count <= 256 ? 6 : 7)
        rate_code = Flac.sample_rate_code(@rate)
        writer.write(block_code, 4)
        writer.write(rate_code, 4)
        writer.write(assignment, 4)
        writer.write(Flac.sample_size_code(@bits), 3)
        writer.write(0, 1)
        write_utf8(writer, number)
        writer.write(count - 1, 8) if block_code == 6
        writer.write(count - 1, 16) if block_code == 7
        header = writer.to_slice
        writer.write(CRC.crc8(header), 8)
        subframes.each(&.write(writer))
        writer.align
        writer.write(CRC.crc16(writer.to_slice), 16)
        writer.to_slice.dup
      end

      private def choose_channels(planar : Array(Slice(Int64)), count : Int32) : {Int32, Array(Subframe)}
        if @channels == 2
          left = planar[0]
          right = planar[1]
          side = Slice(Int64).new(count) { |index| left[index] - right[index] }
          mid = Slice(Int64).new(count) { |index| (left[index] + right[index]) >> 1 }
          l = Subframe.best(left, @bits, @options)
          r = Subframe.best(right, @bits, @options)
          s = Subframe.best(side, @bits + 1, @options)
          m = Subframe.best(mid, @bits, @options)
          options = [{1, [l, r]}, {8, [l, s]}, {9, [s, r]}, {10, [m, s]}]
          options.min_by { |(_assignment, pair)| pair.sum(&.bit_count) }
        else
          {@channels - 1, planar.map { |data| Subframe.best(data, @bits, @options) }}
        end
      end

      private def write_utf8(writer : BitWriter, value : Int32) : Nil
        if value < 0x80
          writer.write(value, 8)
          return
        end
        extra = value < 0x800 ? 1 : (value < 0x10000 ? 2 : (value < 0x200000 ? 3 : (value < 0x4000000 ? 4 : 5)))
        lead = ((0xff << (7 - extra)) & 0xff) | (value >> (6 * extra))
        writer.write(lead & 0xff, 8)
        extra.times do |index|
          shift = 6 * (extra - 1 - index)
          writer.write(0x80 | ((value >> shift) & 0x3f), 8)
        end
      end
    end

    # One encoded channel of a frame.
    private class Subframe
      enum Kind
        Constant
        Verbatim
        Fixed
        Lpc
      end

      getter bit_count : Int64

      def initialize(@kind : Kind, @data : Slice(Int64), @bits : Int32, @wasted : Int32, @order : Int32 = 0,
                     @coefficients : Array(Int64) = [] of Int64, @precision : Int32 = 0, @shift : Int32 = 0,
                     @residual : Residual? = nil)
        header = 8 + (@wasted > 0 ? @wasted : 0)
        sample_bits = (@bits - @wasted).to_i64
        @bit_count = header.to_i64 + case @kind
        in .constant? then sample_bits
        in .verbatim? then sample_bits * @data.size
        in .fixed?    then sample_bits * @order + residual_bits
        in .lpc?      then sample_bits * @order + 4 + 5 + @precision.to_i64 * @order + residual_bits
        end
      end

      private def residual_bits : Int64
        @residual.try(&.bit_count) || 0_i64
      end

      def self.best(data : Slice(Int64), bits : Int32, options : Options) : Subframe
        first = data[0]
        if data.all? { |value| value == first }
          return new(Kind::Constant, data, bits, 0)
        end
        combined = data.reduce(0_i64) { |acc, value| acc | value }
        wasted = 0
        while wasted < bits - 1 && (combined >> wasted) & 1 == 0
          wasted += 1
        end
        if wasted > 0
          data = data.map { |value| value >> wasted }
        end
        best = new(Kind::Verbatim, data, bits, wasted)
        best = best_fixed(data, bits, wasted, options, best)
        best_lpc(data, bits, wasted, options, best)
      end

      private def self.best_fixed(data : Slice(Int64), bits : Int32, wasted : Int32, options : Options, best : Subframe) : Subframe
        5.times do |order|
          break if order >= data.size
          residual = fixed_residual(data, order)
          next unless residual
          coded = Residual.encode(residual, order, data.size, options.max_partition_order)
          candidate = new(Kind::Fixed, data, bits, wasted, order, residual: coded)
          best = candidate if candidate.bit_count < best.bit_count
        end
        best
      end

      private def self.best_lpc(data : Slice(Int64), bits : Int32, wasted : Int32, options : Options, best : Subframe) : Subframe
        max_order = {options.max_lpc_order, data.size - 1}.min
        return best if max_order <= 0
        precision = bits - wasted <= 16 ? 14 : 15
        lpc = Lpc.coefficients(data, max_order)
        (1..max_order).each do |order|
          coefficients = lpc[order - 1]?
          next unless coefficients
          quantized, shift = Lpc.quantize(coefficients, precision)
          residual = Lpc.residual(data, quantized, shift)
          next unless residual
          coded = Residual.encode(residual, order, data.size, options.max_partition_order)
          candidate = new(Kind::Lpc, data, bits, wasted, order, quantized, precision, shift, coded)
          best = candidate if candidate.bit_count < best.bit_count
        end
        best
      end

      def write(writer : BitWriter) : Nil
        writer.write(0, 1)
        case @kind
        in .constant? then writer.write(0, 6)
        in .verbatim? then writer.write(1, 6)
        in .fixed?    then writer.write(8 | @order, 6)
        in .lpc?      then writer.write(32 | (@order - 1), 6)
        end
        if @wasted > 0
          writer.write(1, 1)
          writer.write_unary(@wasted - 1)
        else
          writer.write(0, 1)
        end
        sample_bits = @bits - @wasted
        case @kind
        in .constant?
          writer.write_signed(@data[0], sample_bits)
        in .verbatim?
          @data.each { |value| writer.write_signed(value, sample_bits) }
        in .fixed?
          @order.times { |index| writer.write_signed(@data[index], sample_bits) }
          @residual.try(&.write(writer))
        in .lpc?
          @order.times { |index| writer.write_signed(@data[index], sample_bits) }
          writer.write(@precision - 1, 4)
          writer.write_signed(@shift, 5)
          @coefficients.each { |coefficient| writer.write_signed(coefficient, @precision) }
          @residual.try(&.write(writer))
        end
      end

      def self.fixed_residual(data : Slice(Int64), order : Int32) : Slice(Int64)?
        coefficients = Flac.fixed_coefficients(order)
        residual = Slice(Int64).new(data.size - order)
        (order...data.size).each do |index|
          prediction = 0_i64
          coefficients.each_with_index { |coefficient, j| prediction += coefficient * data[index - 1 - j] }
          value = data[index] - prediction
          return unless Int32::MIN <= value <= Int32::MAX
          residual[index - order] = value
        end
        residual
      end
    end

    # Partitioned Rice coding of a residual.
    private class Residual
      getter bit_count : Int64

      def initialize(@values : Slice(Int64), @order : Int32, @partition_order : Int32, @parameters : Array(Int32),
                     @method : Int32, @bit_count : Int64)
      end

      def self.encode(values : Slice(Int64), predictor_order : Int32, block_size : Int32, max_order : Int32) : Residual
        folded = values.map { |value| value >= 0 ? (value.to_u64 << 1) : (((-value).to_u64 << 1) - 1) }
        best = nil
        (0..max_order).each do |partition_order|
          break if block_size % (1 << partition_order) != 0
          partition_size = block_size >> partition_order
          break if partition_size < predictor_order || partition_size == 0
          parameters = [] of Int32
          total = 2_i64 + 4
          offset = 0
          (1 << partition_order).times do |partition|
            count = partition == 0 ? partition_size - predictor_order : partition_size
            k, bits = best_parameter(folded, offset, count)
            parameters << k
            total += bits
            offset += count
          end
          method = parameters.any? { |k| k > 14 } ? 1 : 0
          total += (method == 1 ? 5 : 4).to_i64 * parameters.size
          if best.nil? || total < best.bit_count
            best = new(values, predictor_order, partition_order, parameters, method, total)
          end
        end
        best || raise ArgumentError.new("No valid FLAC partition order")
      end

      def self.best_parameter(folded : Slice(UInt64), offset : Int32, count : Int32) : {Int32, Int64}
        return {0, 0_i64} if count == 0
        sum = 0_u64
        count.times { |index| sum += folded[offset + index] }
        mean = sum // count.to_u64
        guess = 0
        while guess < 30 && (1_u64 << (guess + 1)) <= mean + 1
          guess += 1
        end
        best_k = 0
        best_bits = Int64::MAX
        ({guess - 1, 0}.max..{guess + 1, 30}.min).each do |k|
          bits = count.to_i64 * (k + 1)
          count.times { |index| bits += (folded[offset + index] >> k).to_i64 }
          if bits < best_bits
            best_bits = bits
            best_k = k
          end
        end
        {best_k, best_bits}
      end

      def write(writer : BitWriter) : Nil
        writer.write(@method, 2)
        writer.write(@partition_order, 4)
        offset = 0
        parameter_bits = @method == 1 ? 5 : 4
        partition_size = (@values.size + @order) >> @partition_order
        @parameters.each_with_index do |k, partition|
          count = partition == 0 ? partition_size - @order : partition_size
          writer.write(k, parameter_bits)
          count.times { |index| writer.write_rice(@values[offset + index], k) }
          offset += count
        end
      end
    end

    # Linear prediction analysis for the encoder.
    module Lpc
      # Coefficient sets for orders 1..*max_order* (index `order - 1`) from
      # the Tukey(0.5)-windowed autocorrelation by Levinson-Durbin. Orders
      # past a singular point are omitted.
      def self.coefficients(data : Slice(Int64), max_order : Int32) : Array(Array(Float64))
        n = data.size
        windowed = Slice(Float64).new(n) { |index| data[index] * tukey(index, n, 0.5) }
        autoc = Array.new(max_order + 1) do |lag|
          sum = 0.0
          (lag...n).each { |index| sum += windowed[index] * windowed[index - lag] }
          sum
        end
        result = [] of Array(Float64)
        return result if autoc[0] == 0.0
        error = autoc[0] * (1.0 + 1e-10)
        lpc = [] of Float64
        (1..max_order).each do |order|
          acc = autoc[order]
          (order - 1).times { |j| acc -= lpc[j] * autoc[order - 1 - j] }
          reflection = acc / error
          next_lpc = Array.new(order, 0.0)
          (order - 1).times { |j| next_lpc[j] = lpc[j] - reflection * lpc[order - 2 - j] }
          next_lpc[order - 1] = reflection
          lpc = next_lpc
          error *= 1.0 - reflection * reflection
          break unless error > 0.0 && error.finite?
          result << lpc.dup
        end
        result
      end

      def self.tukey(index : Int32, n : Int32, p : Float64) : Float64
        return 1.0 if n <= 1
        taper = (p * (n - 1) / 2.0)
        return 1.0 if taper <= 0.0
        if index < taper
          0.5 - 0.5 * ::Math.cos(::Math::PI * index / taper)
        elsif index > n - 1 - taper
          0.5 - 0.5 * ::Math.cos(::Math::PI * (n - 1 - index) / taper)
        else
          1.0
        end
      end

      # Quantizes *coefficients* to *precision*-bit integers with error
      # feedback, returning them with the right shift to apply.
      def self.quantize(coefficients : Array(Float64), precision : Int32) : {Array(Int64), Int32}
        max = coefficients.max_of(&.abs)
        qmax = (1_i64 << (precision - 1)) - 1
        qmin = -(1_i64 << (precision - 1))
        return {coefficients.map { 0_i64 }, 0} if max <= 0.0
        _, exponent = ::Math.frexp(max)
        shift = (precision - 1 - exponent).clamp(0, 15)
        quantized = [] of Int64
        error = 0.0
        coefficients.each do |coefficient|
          error += coefficient * (1 << shift)
          q = error.round.to_i64.clamp(qmin, qmax)
          error -= q
          quantized << q
        end
        {quantized, shift}
      end

      # The prediction residual, or nil if any value overflows 32 bits.
      def self.residual(data : Slice(Int64), coefficients : Array(Int64), shift : Int32) : Slice(Int64)?
        order = coefficients.size
        residual = Slice(Int64).new(data.size - order)
        (order...data.size).each do |index|
          sum = 0_i64
          coefficients.each_with_index { |coefficient, j| sum += coefficient * data[index - 1 - j] }
          value = data[index] - (sum >> shift)
          return unless Int32::MIN <= value <= Int32::MAX
          residual[index - order] = value
        end
        residual
      end
    end
  end
end
