module Garnet::AudioEdit
  # Sample formats for writing PCM files.
  enum SampleFormat
    Int16
    Int24
    Int32
    Float32

    def bits : ::Int32
      case self
      in .int16?   then 16
      in .int24?   then 24
      in .int32?   then 32
      in .float32? then 32
      end
    end

    def self.from_json_name(name : String) : SampleFormat
      case name
      when "int16", "16"    then Int16
      when "int24", "24"    then Int24
      when "int32", "32"    then SampleFormat::Int32
      when "float32", "f32" then SampleFormat::Float32
      else
        raise Error.new("Unknown sample format #{name.inspect} (expected int16, int24, int32, float32)", "invalid_value")
      end
    end
  end

  # Float to integer PCM conversion shared by the WAV and FLAC writers:
  # scale by `2^(bits-1)`, round half away from zero, clamp to the integer
  # range. Reading divides by the same power of two, so integer samples
  # round-trip exactly.
  module Pcm
    def self.quantize(sample : Float32, bits : Int32) : Int32
      scale = (1_i64 << (bits - 1)).to_f64
      value = (sample.to_f64 * scale).round
      value.clamp(-scale, scale - 1.0).to_i32
    end

    def self.dequantize(value : Int32, bits : Int32) : Float32
      (value.to_f64 / (1_i64 << (bits - 1))).to_f32
    end
  end

  # Writes and reads RIFF WAVE files.
  #
  # Writes 16/24/32-bit integer or 32-bit float PCM, using
  # `WAVE_FORMAT_EXTENSIBLE` for more than two channels or more than 16
  # bits. Reads 8/16/24/32-bit integer and 32/64-bit float PCM, plain or
  # extensible, at the file's own rate and channel count.
  module Wav
    PCM        =      1_u16
    IEEE_FLOAT =      3_u16
    EXTENSIBLE = 0xFFFE_u16

    def self.encode(buffer : SampleBuffer, format : SampleFormat = SampleFormat::Int24) : Bytes
      io = IO::Memory.new
      write(io, buffer, format)
      io.to_slice
    end

    def self.write(io : IO, buffer : SampleBuffer, format : SampleFormat = SampleFormat::Int24) : Nil
      bits = format.bits
      bytes_per_sample = bits // 8
      block_align = bytes_per_sample * buffer.channels
      data_size = buffer.frames.to_i64 * block_align
      raise Error.new("Audio too long for a WAV file", "invalid_value") if data_size > UInt32::MAX - 100
      extensible = buffer.channels > 2 || bits > 16
      fmt_size = extensible ? 40 : 16
      tag = format.float32? ? IEEE_FLOAT : PCM
      io << "RIFF"
      io.write_bytes((4 + 8 + fmt_size + 8 + data_size).to_u32, IO::ByteFormat::LittleEndian)
      io << "WAVEfmt "
      io.write_bytes(fmt_size.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(extensible ? EXTENSIBLE : tag, IO::ByteFormat::LittleEndian)
      io.write_bytes(buffer.channels.to_u16, IO::ByteFormat::LittleEndian)
      io.write_bytes(buffer.sample_rate.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes((buffer.sample_rate * block_align).to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(block_align.to_u16, IO::ByteFormat::LittleEndian)
      io.write_bytes(bits.to_u16, IO::ByteFormat::LittleEndian)
      if extensible
        io.write_bytes(22_u16, IO::ByteFormat::LittleEndian)
        io.write_bytes(bits.to_u16, IO::ByteFormat::LittleEndian)
        io.write_bytes(channel_mask(buffer.channels), IO::ByteFormat::LittleEndian)
        io.write_bytes(tag, IO::ByteFormat::LittleEndian)
        # The rest of the KSDATAFORMAT_SUBTYPE GUID 0000xxxx-0000-0010-8000-00aa00389b71.
        io.write(Bytes[0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
      end
      io << "data"
      io.write_bytes(data_size.to_u32, IO::ByteFormat::LittleEndian)
      scratch = Bytes.new(BLOCK_FRAMES * block_align)
      buffer.each_chunk do |chunk, _first|
        position = 0
        chunk.each do |sample|
          case format
          in .float32?
            IO::ByteFormat::LittleEndian.encode(sample, scratch[position, 4])
          in .int16?
            IO::ByteFormat::LittleEndian.encode(Pcm.quantize(sample, 16).to_i16, scratch[position, 2])
          in .int24?
            value = Pcm.quantize(sample, 24)
            scratch[position] = (value & 0xff).to_u8
            scratch[position + 1] = ((value >> 8) & 0xff).to_u8
            scratch[position + 2] = ((value >> 16) & 0xff).to_u8
          in .int32?
            IO::ByteFormat::LittleEndian.encode(Pcm.quantize(sample, 32), scratch[position, 4])
          end
          position += bytes_per_sample
        end
        io.write(scratch[0, position])
      end
    end

    # Standard speaker positions for the first *channels* channels.
    def self.channel_mask(channels : Int32) : UInt32
      case channels
      when 1 then 0x4_u32
      when 2 then 0x3_u32
      when 6 then 0x3F_u32
      when 8 then 0x63F_u32
      else        channels >= 32 ? 0_u32 : ((1_u32 << channels) - 1)
      end
    end

    # The `fmt ` chunk fields that matter for decoding.
    record Format, tag : UInt16, channels : Int32, rate : Int32, bits : Int32

    def self.decode(data : Bytes) : SampleBuffer
      raise Error.new("Not a RIFF WAVE file", "invalid_file") unless data.size >= 12 && String.new(data[0, 4]) == "RIFF" && String.new(data[8, 4]) == "WAVE"
      format, raw = read_chunks(data)
      begin
        AudioEdit.check_format(format.channels, format.rate)
      rescue ex : ArgumentError
        raise Error.new("Unsupported WAV format: #{ex.message}", "invalid_file")
      end
      bits = format.bits
      unless (format.tag == PCM && {8, 16, 24, 32}.includes?(bits)) || (format.tag == IEEE_FLOAT && {32, 64}.includes?(bits))
        raise Error.new("Unsupported WAV encoding (format #{format.tag}, #{bits} bits)", "invalid_file")
      end
      width = bits // 8
      frames = raw.size // (width * format.channels)
      output = Slice(Float32).new(frames * format.channels) { |index| sample(raw, index * width, format) }
      SampleBuffer.from_interleaved(output, format.channels, format.rate)
    end

    private def self.read_chunks(data : Bytes) : {Format, Bytes}
      position = 12
      format = nil
      samples = nil
      while position + 8 <= data.size
        id = String.new(data[position, 4])
        body = position + 8
        size = {IO::ByteFormat::LittleEndian.decode(UInt32, data[position + 4, 4]).to_i64, (data.size - body).to_i64}.min
        case id
        when "fmt " then format = read_format(data[body, size])
        when "data" then samples = data[body, size]
        end
        position = body + size + (size & 1)
      end
      {format || raise(Error.new("WAV file has no fmt chunk", "invalid_file")),
       samples || raise(Error.new("WAV file has no data chunk", "invalid_file"))}
    end

    private def self.read_format(chunk : Bytes) : Format
      raise Error.new("WAV fmt chunk too short", "invalid_file") if chunk.size < 16
      tag = IO::ByteFormat::LittleEndian.decode(UInt16, chunk[0, 2])
      if tag == EXTENSIBLE
        raise Error.new("WAV extensible fmt chunk too short", "invalid_file") if chunk.size < 40
        tag = IO::ByteFormat::LittleEndian.decode(UInt16, chunk[24, 2])
      end
      Format.new(tag, IO::ByteFormat::LittleEndian.decode(UInt16, chunk[2, 2]).to_i,
        IO::ByteFormat::LittleEndian.decode(UInt32, chunk[4, 4]).to_i,
        IO::ByteFormat::LittleEndian.decode(UInt16, chunk[14, 2]).to_i)
    end

    private def self.sample(raw : Bytes, at : Int32, format : Format) : Float32
      if format.tag == IEEE_FLOAT
        return format.bits == 32 ? IO::ByteFormat::LittleEndian.decode(Float32, raw[at, 4]) : IO::ByteFormat::LittleEndian.decode(Float64, raw[at, 8]).to_f32
      end
      case format.bits
      when  8 then (raw[at].to_i32 - 128) / 128_f32
      when 16 then Pcm.dequantize(IO::ByteFormat::LittleEndian.decode(Int16, raw[at, 2]).to_i32, 16)
      when 24
        value = raw[at].to_i32 | (raw[at + 1].to_i32 << 8) | (raw[at + 2].to_i32 << 16)
        value -= 1 << 24 if value >= 1 << 23
        Pcm.dequantize(value, 24)
      else Pcm.dequantize(IO::ByteFormat::LittleEndian.decode(Int32, raw[at, 4]), 32)
      end
    end
  end
end
