module Garnet::AudioEdit
  # Pure-Crystal MD5 (RFC 1321) for the FLAC STREAMINFO signature, so
  # encoding needs no OpenSSL. Not for security.
  class MD5
    S = StaticArray[7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
      5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
      4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
      6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]

    K = StaticArray[
      0xd76aa478_u32, 0xe8c7b756_u32, 0x242070db_u32, 0xc1bdceee_u32,
      0xf57c0faf_u32, 0x4787c62a_u32, 0xa8304613_u32, 0xfd469501_u32,
      0x698098d8_u32, 0x8b44f7af_u32, 0xffff5bb1_u32, 0x895cd7be_u32,
      0x6b901122_u32, 0xfd987193_u32, 0xa679438e_u32, 0x49b40821_u32,
      0xf61e2562_u32, 0xc040b340_u32, 0x265e5a51_u32, 0xe9b6c7aa_u32,
      0xd62f105d_u32, 0x02441453_u32, 0xd8a1e681_u32, 0xe7d3fbc8_u32,
      0x21e1cde6_u32, 0xc33707d6_u32, 0xf4d50d87_u32, 0x455a14ed_u32,
      0xa9e3e905_u32, 0xfcefa3f8_u32, 0x676f02d9_u32, 0x8d2a4c8a_u32,
      0xfffa3942_u32, 0x8771f681_u32, 0x6d9d6122_u32, 0xfde5380c_u32,
      0xa4beea44_u32, 0x4bdecfa9_u32, 0xf6bb4b60_u32, 0xbebfbc70_u32,
      0x289b7ec6_u32, 0xeaa127fa_u32, 0xd4ef3085_u32, 0x04881d05_u32,
      0xd9d4d039_u32, 0xe6db99e5_u32, 0x1fa27cf8_u32, 0xc4ac5665_u32,
      0xf4292244_u32, 0x432aff97_u32, 0xab9423a7_u32, 0xfc93a039_u32,
      0x655b59c3_u32, 0x8f0ccc92_u32, 0xffeff47d_u32, 0x85845dd1_u32,
      0x6fa87e4f_u32, 0xfe2ce6e0_u32, 0xa3014314_u32, 0x4e0811a1_u32,
      0xf7537e82_u32, 0xbd3af235_u32, 0x2ad7d2bb_u32, 0xeb86d391_u32,
    ]

    @state : StaticArray(UInt32, 4) = StaticArray[0x67452301_u32, 0xefcdab89_u32, 0x98badcfe_u32, 0x10325476_u32]
    @buffer = StaticArray(UInt8, 64).new(0_u8)
    @buffered = 0
    @length = 0_u64
    @finished = false

    def update(data : Bytes) : self
      raise ArgumentError.new("MD5 already finished") if @finished
      @length &+= data.size.to_u64
      offset = 0
      while offset < data.size
        take = {64 - @buffered, data.size - offset}.min
        take.times { |index| @buffer[@buffered + index] = data[offset + index] }
        @buffered += take
        offset += take
        if @buffered == 64
          transform
          @buffered = 0
        end
      end
      self
    end

    def update(byte : UInt8) : self
      @length &+= 1
      @buffer[@buffered] = byte
      @buffered += 1
      if @buffered == 64
        transform
        @buffered = 0
      end
      self
    end

    # The 16-byte digest. The hasher cannot be updated afterwards.
    def final : Bytes
      raise ArgumentError.new("MD5 already finished") if @finished
      bits = @length &* 8
      length = @length
      update(0x80_u8)
      while @buffered != 56
        update(0_u8)
      end
      8.times { |index| update(((bits >> (index * 8)) & 0xff).to_u8) }
      @length = length
      @finished = true
      digest = Bytes.new(16)
      4.times { |word| 4.times { |byte| digest[word * 4 + byte] = ((@state[word] >> (byte * 8)) & 0xff).to_u8 } }
      digest
    end

    def self.hexdigest(data : Bytes) : String
      new.update(data).final.hexstring
    end

    private def transform : Nil
      m = StaticArray(UInt32, 16).new do |i|
        @buffer[i * 4].to_u32 | (@buffer[i * 4 + 1].to_u32 << 8) | (@buffer[i * 4 + 2].to_u32 << 16) | (@buffer[i * 4 + 3].to_u32 << 24)
      end
      a, b, c, d = @state[0], @state[1], @state[2], @state[3]
      64.times do |i|
        f, g = case i
               when 0..15  then {(b & c) | (~b & d), i}
               when 16..31 then {(d & b) | (~d & c), (5 * i + 1) % 16}
               when 32..47 then {b ^ c ^ d, (3 * i + 5) % 16}
               else             {c ^ (b | ~d), (7 * i) % 16}
               end
        f = f &+ a &+ K[i] &+ m[g]
        a = d
        d = c
        c = b
        b = b &+ ((f << S[i]) | (f >> (32 - S[i])))
      end
      @state[0] &+= a
      @state[1] &+= b
      @state[2] &+= c
      @state[3] &+= d
    end
  end
end
