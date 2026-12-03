module Garnet::AudioEdit
  # A short-time Fourier transform of part of a buffer, for spectrogram
  # views and spectral inspection.
  #
  # Column `c` is the Hann-windowed FFT of the *fft_size* frames centered on
  # frame `start + c * hop` (zero-padded past either end), stored as
  # magnitude in dBFS (a full-scale sine reads about 0 dB) for bins
  # `0..fft_size / 2`. Values are clamped below at `floor_db`.
  class Spectrogram
    getter fft_size : Int32
    getter hop : Int32
    getter start : Int32
    getter columns : Int32
    getter bins : Int32
    getter sample_rate : Int32
    getter floor_db : Float64
    @data : Slice(Float32)

    def initialize(@fft_size : Int32, @hop : Int32, @start : Int32, @columns : Int32, @sample_rate : Int32,
                   @floor_db : Float64, @data : Slice(Float32))
      @bins = @fft_size // 2 + 1
    end

    # Computes columns covering frames `[start, start + count)` on the
    # channel mix, or on one *channel*.
    def self.compute(buffer : SampleBuffer, start : Int32 = 0, count : Int32 = buffer.frames - start,
                     fft_size : Int32 = 1024, hop : Int32 = fft_size // 4, channel : Int32? = nil,
                     floor_db : Float64 = -120.0) : Spectrogram
      raise ArgumentError.new("Spectrogram hop must be > 0") unless hop > 0
      fft = FFT.new(fft_size)
      window = Window.hann(fft_size)
      # Normalize so a full-scale sine peaks at 0 dB: the window's coherent gain is sum/2.
      norm = 2.0 / window.sum
      columns = count <= 0 ? 0 : (count + hop - 1) // hop
      bins = fft_size // 2 + 1
      data = Slice(Float32).new(columns * bins, floor_db.to_f32)
      re = Slice(Float64).new(fft_size)
      im = Slice(Float64).new(fft_size)
      half = fft_size // 2
      columns.times do |column|
        center = start + column * hop
        first = center - half
        read_first = first.clamp(0, buffer.frames)
        read_last = (first + fft_size).clamp(0, buffer.frames)
        samples = if read_last > read_first
                    channel ? buffer.read_channel(channel, read_first, read_last - read_first) : buffer.read_mono(read_first, read_last - read_first)
                  else
                    Slice(Float32).empty
                  end
        fft_size.times do |index|
          source = first + index - read_first
          re[index] = 0 <= source < samples.size ? samples[source].to_f64 * window[index] : 0.0
          im[index] = 0.0
        end
        fft.forward(re, im)
        bins.times do |bin|
          magnitude = ::Math.sqrt(re[bin] ** 2 + im[bin] ** 2) * norm
          db = magnitude > 0.0 ? 20.0 * ::Math.log10(magnitude) : floor_db
          data[column * bins + bin] = {db, floor_db}.max.to_f32
        end
      end
      new(fft_size, hop, start, columns, buffer.sample_rate, floor_db, data)
    end

    def magnitude_db(column : Int32, bin : Int32) : Float32
      @data[column * @bins + bin]
    end

    # Read-only view of column *column*'s bins.
    def column(column : Int32) : Slice(Float32)
      Slice.new(@data.to_unsafe + column * @bins, @bins, read_only: true)
    end

    def bin_frequency(bin : Int32) : Float64
      bin * @sample_rate / @fft_size.to_f64
    end

    # The center frame of column *column*.
    def column_frame(column : Int32) : Int32
      @start + column * @hop
    end

    # The bin with the largest magnitude in *column*.
    def peak_bin(column : Int32) : Int32
      best = 0
      @bins.times { |bin| best = bin if magnitude_db(column, bin) > magnitude_db(column, best) }
      best
    end
  end
end
