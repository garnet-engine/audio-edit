require "spec"
require "file_utils"
require "../src/garnet-audio-edit"

alias AE = Garnet::AudioEdit

module SpecSignals
  # A sine of *amplitude* at *freq* Hz on every channel.
  def self.sine(freq : Float64, seconds : Float64, rate : Int32 = 48_000, amplitude : Float64 = 0.5,
                channels : Int32 = 1, phase : Float64 = 0.0) : AE::SampleBuffer
    frames = (seconds * rate).round.to_i
    data = Slice(Float32).new(frames * channels) do |index|
      frame = index // channels
      (amplitude * Math.sin(2.0 * Math::PI * freq * frame / rate + phase)).to_f32
    end
    AE::SampleBuffer.from_interleaved(data, channels, rate)
  end

  # Deterministic pseudo-random samples in [-amplitude, amplitude], built
  # from integer arithmetic only so checksums match on every platform.
  def self.noise(frames : Int32, channels : Int32 = 1, rate : Int32 = 48_000, seed : UInt32 = 1_u32,
                 amplitude : Float32 = 0.5_f32) : AE::SampleBuffer
    state = seed
    data = Slice(Float32).new(frames * channels) do
      state = state &* 1664525_u32 &+ 1013904223_u32
      ((state >> 16).to_i32 - 32768) / 32768_f32 * amplitude
    end
    AE::SampleBuffer.from_interleaved(data, channels, rate)
  end

  # Concatenates buffers.
  def self.join(*parts : AE::SampleBuffer) : AE::SampleBuffer
    result = parts.first
    parts.to_a[1..].each { |part| result = result.concat(part) }
    result
  end

  # The frequency of the strongest bin in a long FFT of *buffer*'s mix.
  def self.dominant_frequency(buffer : AE::SampleBuffer, fft_size : Int32 = 8192) : Float64
    spectrogram = AE::Spectrogram.compute(buffer, buffer.frames // 2, 1, fft_size: fft_size, hop: fft_size)
    spectrogram.bin_frequency(spectrogram.peak_bin(0))
  end
end

# A renderer whose takes come from memory, counting loads.
class MemoryTakes
  getter loads = 0
  getter buffers = {} of String => AE::SampleBuffer

  def renderer : AE::Renderer
    AE::Renderer.new(Dir.current, ->(file : String) {
      @loads += 1
      @buffers[file]? || raise AE::Error.new("No take file #{file}", "invalid_file")
    })
  end
end
