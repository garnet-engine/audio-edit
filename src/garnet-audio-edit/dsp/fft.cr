module Garnet::AudioEdit
  # In-place iterative radix-2 complex FFT on split real/imaginary arrays.
  #
  # Twiddle factors and the bit-reversal table are computed once per size.
  class FFT
    getter size : Int32
    @cos : Slice(Float64)
    @sin : Slice(Float64)
    @reverse : Slice(Int32)

    def initialize(@size : Int32)
      unless @size >= 2 && @size & (@size - 1) == 0
        raise ArgumentError.new("FFT size must be a power of two >= 2")
      end
      half = @size // 2
      @cos = Slice(Float64).new(half) { |k| ::Math.cos(-2.0 * ::Math::PI * k / @size) }
      @sin = Slice(Float64).new(half) { |k| ::Math.sin(-2.0 * ::Math::PI * k / @size) }
      bits = 0
      while (1 << bits) < @size
        bits += 1
      end
      @reverse = Slice(Int32).new(@size) do |index|
        value = 0
        bits.times { |bit| value |= ((index >> bit) & 1) << (bits - 1 - bit) }
        value
      end
    end

    # Forward transform of (*re*, *im*) in place.
    def forward(re : Slice(Float64), im : Slice(Float64)) : Nil
      raise ArgumentError.new("FFT input must have #{@size} values") unless re.size == @size && im.size == @size
      @size.times do |index|
        other = @reverse[index]
        if other > index
          re[index], re[other] = re[other], re[index]
          im[index], im[other] = im[other], im[index]
        end
      end
      length = 2
      while length <= @size
        half = length // 2
        step = @size // length
        start = 0
        while start < @size
          half.times do |k|
            wr = @cos[k * step]
            wi = @sin[k * step]
            a = start + k
            b = a + half
            tr = re[b] * wr - im[b] * wi
            ti = re[b] * wi + im[b] * wr
            re[b] = re[a] - tr
            im[b] = im[a] - ti
            re[a] += tr
            im[a] += ti
          end
          start += length
        end
        length *= 2
      end
    end

    # Inverse transform in place, scaled by `1 / size`.
    def inverse(re : Slice(Float64), im : Slice(Float64)) : Nil
      im.map! { |value| -value }
      forward(re, im)
      scale = 1.0 / @size
      re.map! { |value| value * scale }
      im.map! { |value| -value * scale }
    end
  end

  # Window functions for spectral analysis.
  module Window
    # Periodic Hann window of *size* points.
    def self.hann(size : Int32) : Slice(Float64)
      Slice(Float64).new(size) { |index| 0.5 - 0.5 * ::Math.cos(2.0 * ::Math::PI * index / size) }
    end

    # Zeroth-order modified Bessel function of the first kind, for Kaiser windows.
    def self.bessel_i0(x : Float64) : Float64
      sum = 1.0
      term = 1.0
      k = 1
      loop do
        term *= (x / (2.0 * k)) ** 2
        sum += term
        break if term < sum * 1e-12
        k += 1
      end
      sum
    end

    # Kaiser window value at *position* in [-1, 1] with shape *beta*.
    def self.kaiser(position : Float64, beta : Float64) : Float64
      return 0.0 if position.abs > 1.0
      bessel_i0(beta * ::Math.sqrt(1.0 - position * position)) / bessel_i0(beta)
    end
  end
end
