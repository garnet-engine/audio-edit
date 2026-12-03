module Garnet::AudioEdit
  module Flac
    # A decoded FLAC stream: integer samples exactly as encoded.
    record Decoded, sample_rate : Int32, channels : Int32, bits : Int32, samples : Slice(Int32), md5 : Bytes do
      def frames : Int32
        samples.size // channels
      end

      # The samples as floats (`value / 2^(bits-1)`).
      def to_buffer : SampleBuffer
        data = Slice(Float32).new(samples.size) { |index| Pcm.dequantize(samples[index], bits) }
        SampleBuffer.from_interleaved(data, channels, sample_rate)
      end

      # MD5 of the decoded samples, as STREAMINFO stores it.
      def computed_md5 : Bytes
        md5 = MD5.new
        width = (bits + 7) // 8
        bytes = Bytes.new(width)
        samples.each do |value|
          width.times { |byte| bytes[byte] = ((value >> (byte * 8)) & 0xff).to_u8 }
          md5.update(bytes)
        end
        md5.final
      end
    end

    # Decodes a whole FLAC file (RFC 9639): every block size, sample-rate
    # and sample-size code, fixed and variable blocking, wasted bits,
    # constant/verbatim/fixed/LPC subframes, both Rice methods with escape
    # partitions, and all stereo decorrelation modes. Frame CRCs are
    # checked; with *verify_md5*, so is the STREAMINFO signature.
    def self.decode(data : Bytes, verify_md5 : Bool = true) : Decoded
      raise Error.new("Not a FLAC file", "invalid_file") unless data.size >= 42 && String.new(data[0, 4]) == "fLaC"
      position, info = read_metadata(data)
      rate, channels, bits, total, md5 = info
      samples = Array(Int32).new(total > 0 ? total.to_i * channels : 0)
      while position < data.size
        position = decode_frame(data, position, rate, channels, bits, samples)
      end
      if total > 0 && samples.size != total * channels
        raise Error.new("FLAC stream holds #{samples.size // channels} frames, STREAMINFO says #{total}", "invalid_file")
      end
      decoded = Decoded.new(rate, channels, bits, Slice.new(samples.size) { |index| samples[index] }, md5)
      if verify_md5 && !md5.all?(&.zero?) && decoded.computed_md5 != md5
        raise Error.new("FLAC MD5 signature mismatch", "invalid_file")
      end
      decoded
    end

    # Reads the metadata blocks, returning the first frame's offset and
    # STREAMINFO's `{rate, channels, bits, total frames, md5}`.
    private def self.read_metadata(data : Bytes) : {Int32, {Int32, Int32, Int32, Int64, Bytes}}
      position = 4
      info = nil
      loop do
        raise Error.new("Truncated FLAC metadata", "invalid_file") if position + 4 > data.size
        header = data[position]
        length = (data[position + 1].to_i << 16) | (data[position + 2].to_i << 8) | data[position + 3].to_i
        body = position + 4
        raise Error.new("Truncated FLAC metadata block", "invalid_file") if body + length > data.size
        if header & 0x7f == 0
          reader = BitReader.new(data, body)
          reader.read(16 + 16 + 24 + 24)
          rate = reader.read(20).to_i
          channels = reader.read(3).to_i + 1
          bits = reader.read(5).to_i + 1
          info = {rate, channels, bits, reader.read(36).to_i64, data[body + 18, 16].dup}
        end
        position = body + length
        break if header & 0x80 != 0
      end
      found = info || raise Error.new("FLAC stream has no STREAMINFO", "invalid_file")
      raise Error.new("FLAC STREAMINFO has no sample rate", "invalid_file") if found[0] == 0
      {position, found}
    end

    private def self.decode_frame(data : Bytes, start : Int32, stream_rate : Int32, stream_channels : Int32,
                                  stream_bits : Int32, output : Array(Int32)) : Int32
      reader = BitReader.new(data, start)
      sync = reader.read(15)
      raise Error.new("Lost FLAC frame sync at byte #{start}", "invalid_file") unless sync == 0x7FFC
      reader.read(1) # blocking strategy
      block_code = reader.read(4).to_i
      rate_code = reader.read(4).to_i
      assignment = reader.read(4).to_i
      size_code = reader.read(3).to_i
      reader.read(1)
      read_utf8(reader)
      block_size = read_block_size(reader, block_code)
      skip_rate(reader, rate_code)
      bits = size_code == 0 ? stream_bits : sample_size(size_code)
      header_end = reader.position
      crc = reader.read(8).to_u8
      raise Error.new("FLAC frame header CRC mismatch", "invalid_file") unless CRC.crc8(data[start, header_end - start]) == crc
      channels = assignment < 8 ? assignment + 1 : 2
      raise Error.new("Reserved FLAC channel assignment", "invalid_file") if assignment > 10
      raise Error.new("FLAC frame channel count differs from STREAMINFO", "invalid_file") unless channels == stream_channels
      decoded = Array.new(channels) do |channel|
        decode_subframe(reader, block_size, side_channel?(assignment, channel) ? bits + 1 : bits)
      end
      reader.align
      footer = reader.position
      crc16 = reader.read(16).to_u16
      raise Error.new("FLAC frame CRC mismatch", "invalid_file") unless CRC.crc16(data[start, footer - start]) == crc16
      interleave(decoded, assignment, block_size, output)
      reader.position
    end

    # Whether *channel* carries the side signal (one extra bit) under *assignment*.
    private def self.side_channel?(assignment : Int32, channel : Int32) : Bool
      case assignment
      when 8, 10 then channel == 1
      when 9     then channel == 0
      else            false
      end
    end

    private def self.read_block_size(reader : BitReader, code : Int32) : Int32
      case code
      when 0    then raise Error.new("Reserved FLAC block size", "invalid_file")
      when 1    then 192
      when 2..5 then 576 << (code - 2)
      when 6    then reader.read(8).to_i + 1
      when 7    then reader.read(16).to_i + 1
      else           256 << (code - 8)
      end
    end

    private def self.skip_rate(reader : BitReader, code : Int32) : Nil
      case code
      when 12     then reader.read(8)
      when 13, 14 then reader.read(16)
      when 15     then raise Error.new("Invalid FLAC sample rate code", "invalid_file")
      end
    end

    private def self.sample_size(code : Int32) : Int32
      case code
      when 1 then 8
      when 2 then 12
      when 4 then 16
      when 5 then 20
      when 6 then 24
      when 7 then 32
      else        raise Error.new("Reserved FLAC sample size", "invalid_file")
      end
    end

    # Undoes stereo decorrelation and appends the frame's samples interleaved.
    private def self.interleave(decoded : Array(Slice(Int64)), assignment : Int32, size : Int32, output : Array(Int32)) : Nil
      size.times do |index|
        case assignment
        when 8
          left = decoded[0][index]
          output << left.to_i32 << (left - decoded[1][index]).to_i32
        when 9
          right = decoded[1][index]
          output << (right + decoded[0][index]).to_i32 << right.to_i32
        when 10
          side = decoded[1][index]
          mid = (decoded[0][index] << 1) | (side & 1)
          output << ((mid + side) >> 1).to_i32 << ((mid - side) >> 1).to_i32
        else
          decoded.each { |channel| output << channel[index].to_i32 }
        end
      end
    end

    private def self.read_utf8(reader : BitReader) : UInt64
      first = reader.read(8)
      return first if first & 0x80 == 0
      extra = 0
      mask = 0x40_u64
      while first & mask != 0
        extra += 1
        mask >>= 1
      end
      value = first & (mask - 1)
      extra.times do
        byte = reader.read(8)
        raise Error.new("Invalid FLAC frame number", "invalid_file") unless byte & 0xC0 == 0x80
        value = (value << 6) | (byte & 0x3f)
      end
      value
    end

    private def self.decode_subframe(reader : BitReader, size : Int32, bits : Int32) : Slice(Int64)
      raise Error.new("FLAC subframe padding bit set", "invalid_file") unless reader.read(1) == 0
      type = reader.read(6).to_i
      wasted = 0
      if reader.read(1) == 1
        wasted = reader.read_unary + 1
      end
      sample_bits = bits - wasted
      samples = Slice(Int64).new(size)
      case type
      when 0
        value = reader.read_signed(sample_bits)
        samples.fill(value)
      when 1
        size.times { |index| samples[index] = reader.read_signed(sample_bits) }
      when 8..12
        order = type - 8
        order.times { |index| samples[index] = reader.read_signed(sample_bits) }
        decode_residual(reader, size, order, samples)
        coefficients = fixed_coefficients(order)
        (order...size).each do |index|
          prediction = 0_i64
          coefficients.each_with_index { |coefficient, j| prediction += coefficient * samples[index - 1 - j] }
          samples[index] += prediction
        end
      when 32..63
        order = type - 31
        order.times { |index| samples[index] = reader.read_signed(sample_bits) }
        precision = reader.read(4).to_i + 1
        raise Error.new("Invalid FLAC LPC precision", "invalid_file") if precision == 16
        shift = reader.read_signed(5).to_i
        raise Error.new("Negative FLAC LPC shift", "invalid_file") if shift < 0
        coefficients = Array.new(order) { reader.read_signed(precision) }
        decode_residual(reader, size, order, samples)
        (order...size).each do |index|
          sum = 0_i64
          coefficients.each_with_index { |coefficient, j| sum += coefficient * samples[index - 1 - j] }
          samples[index] += sum >> shift
        end
      else
        raise Error.new("Reserved FLAC subframe type #{type}", "invalid_file")
      end
      samples.map! { |sample| sample << wasted } if wasted > 0
      samples
    end

    # Decodes the residual into `samples[order...]` (added to later).
    private def self.decode_residual(reader : BitReader, size : Int32, order : Int32, samples : Slice(Int64)) : Nil
      method = reader.read(2).to_i
      raise Error.new("Reserved FLAC residual coding method", "invalid_file") if method > 1
      parameter_bits = method == 0 ? 4 : 5
      escape = method == 0 ? 15 : 31
      partition_order = reader.read(4).to_i
      partitions = 1 << partition_order
      partition_size = size >> partition_order
      raise Error.new("Invalid FLAC partition order", "invalid_file") if partition_size < order || size % partitions != 0
      index = order
      partitions.times do |partition|
        count = partition == 0 ? partition_size - order : partition_size
        k = reader.read(parameter_bits).to_i
        if k == escape
          raw = reader.read(5).to_i
          count.times do
            samples[index] = raw == 0 ? 0_i64 : reader.read_signed(raw)
            index += 1
          end
        else
          count.times do
            samples[index] = reader.read_rice(k)
            index += 1
          end
        end
      end
    end
  end
end
