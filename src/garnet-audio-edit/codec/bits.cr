module Garnet::AudioEdit
  # MSB-first bit writer into a growing byte buffer, with the CRCs FLAC uses.
  class BitWriter
    getter bytes : IO::Memory
    @accumulator = 0_u64
    @count = 0

    def initialize
      @bytes = IO::Memory.new
    end

    # Writes the low *bits* bits of *value* (up to 32 at a time).
    def write(value : Int, bits : Int32) : Nil
      return if bits == 0
      raise ArgumentError.new("Too many bits") if bits > 32
      masked = value.to_u64! & ((1_u64 << bits) - 1)
      @accumulator = (@accumulator << bits) | masked
      @count += bits
      while @count >= 8
        @count -= 8
        @bytes.write_byte(((@accumulator >> @count) & 0xff).to_u8)
      end
      @accumulator &= (1_u64 << @count) - 1
    end

    def write_signed(value : Int, bits : Int32) : Nil
      write(value.to_i64!, bits)
    end

    # Writes *value* in unary: *value* zero bits then a one.
    def write_unary(value : Int32) : Nil
      while value >= 32
        write(0, 32)
        value -= 32
      end
      write(1, value + 1)
    end

    # Writes *value* with Rice parameter *k* (zig-zag folded).
    def write_rice(value : Int64, k : Int32) : Nil
      folded = value >= 0 ? (value.to_u64 << 1) : (((-value).to_u64 << 1) - 1)
      write_unary((folded >> k).to_i32)
      write(folded & ((1_u64 << k) - 1), k) if k > 0
    end

    def align : Nil
      write(0, 8 - @count) if @count > 0
    end

    def aligned? : Bool
      @count == 0
    end

    def to_slice : Bytes
      @bytes.to_slice
    end
  end

  # MSB-first bit reader over a byte slice.
  class BitReader
    getter position : Int32 = 0
    @bit = 0

    def initialize(@data : Bytes, @position : Int32 = 0)
    end

    def read(bits : Int32) : UInt64
      value = 0_u64
      bits.times do
        raise Error.new("Unexpected end of data", "invalid_file") if @position >= @data.size
        value = (value << 1) | ((@data[@position] >> (7 - @bit)) & 1)
        @bit += 1
        if @bit == 8
          @bit = 0
          @position += 1
        end
      end
      value
    end

    def read_signed(bits : Int32) : Int64
      value = read(bits).to_i64
      bits > 0 && value >= (1_i64 << (bits - 1)) ? value - (1_i64 << bits) : value
    end

    def read_unary : Int32
      count = 0
      while read(1) == 0
        count += 1
      end
      count
    end

    def read_rice(k : Int32) : Int64
      folded = (read_unary.to_u64 << k) | read(k)
      (folded & 1) == 0 ? (folded >> 1).to_i64 : -((folded >> 1).to_i64) - 1
    end

    def align : Nil
      if @bit > 0
        @bit = 0
        @position += 1
      end
    end

    def aligned? : Bool
      @bit == 0
    end

    def eof? : Bool
      @position >= @data.size
    end
  end

  module CRC
    CRC8_TABLE = StaticArray(UInt8, 256).new do |index|
      crc = index.to_u8
      8.times { crc = (crc & 0x80) != 0 ? ((crc << 1) ^ 0x07) : (crc << 1) }
      crc
    end

    CRC16_TABLE = StaticArray(UInt16, 256).new do |index|
      crc = index.to_u16 << 8
      8.times { crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x8005) : (crc << 1) }
      crc
    end

    # CRC-8, polynomial x^8 + x^2 + x + 1 (FLAC frame headers).
    def self.crc8(data : Bytes) : UInt8
      crc = 0_u8
      data.each { |byte| crc = CRC8_TABLE[crc ^ byte] }
      crc
    end

    # CRC-16, polynomial x^16 + x^15 + x^2 + 1 (FLAC frames).
    def self.crc16(data : Bytes) : UInt16
      crc = 0_u16
      data.each { |byte| crc = (crc << 8) ^ CRC16_TABLE[((crc >> 8) ^ byte) & 0xff] }
      crc
    end
  end
end
