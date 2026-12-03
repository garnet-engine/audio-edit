require "./spec_helper"

private def quantized(buffer : AE::SampleBuffer, bits : Int32) : Array(Int32)
  buffer.read.to_a.map { |sample| AE::Pcm.quantize(sample, bits) }
end

private def roundtrip(buffer : AE::SampleBuffer, bits : Int32, **options) : AE::Flac::Decoded
  bytes = AE::Flac.encode(buffer, AE::Flac::Options.new(**options, bits: bits))
  decoded = AE::Flac.decode(bytes)
  decoded.sample_rate.should eq buffer.sample_rate
  decoded.channels.should eq buffer.channels
  decoded.bits.should eq bits
  decoded.samples.to_a.should eq quantized(buffer, bits)
  decoded.computed_md5.should eq decoded.md5
  decoded
end

describe AE::MD5 do
  it "matches RFC 1321 test vectors" do
    AE::MD5.hexdigest("".to_slice).should eq "d41d8cd98f00b204e9800998ecf8427e"
    AE::MD5.hexdigest("abc".to_slice).should eq "900150983cd24fb0d6963f7d28e17f72"
    AE::MD5.hexdigest("message digest".to_slice).should eq "f96b697d7cb7938d525a2f31aaf161d0"
    AE::MD5.hexdigest(("1234567890" * 8).to_slice).should eq "57edf4a22be3c955ac49da2e2107b67a"
  end
end

describe AE::Flac do
  it "round-trips 16-bit mono bit-exactly and compresses tonal audio" do
    buffer = SpecSignals.join(SpecSignals.sine(440.0, 0.5, amplitude: 0.6), SpecSignals.noise(3_000, amplitude: 0.05_f32))
    bytes = AE::Flac.encode(buffer, 16)
    bytes.size.should be < buffer.frames * 2 * 0.6
    roundtrip(buffer, 16)
  end

  it "round-trips correlated 24-bit stereo (exercising side-channel coding)" do
    left = SpecSignals.sine(220.0, 0.4, amplitude: 0.7)
    right = left.map { |chunk, _first| chunk.map! { |sample| sample * 0.9_f32 } }
    stereo = AE::ChannelMap.convert(left, 2, [[1.0], [0.0]])
    stereo = stereo.map do |chunk, first|
      (chunk.size // 2).times { |i| chunk[i * 2 + 1] = right.sample(first + i, 0) }
    end
    roundtrip(stereo, 24)
  end

  it "round-trips multichannel, short, constant, odd-length and 8-bit streams" do
    roundtrip(SpecSignals.noise(5_000, channels: 6, rate: 44_100), 16)
    roundtrip(SpecSignals.noise(7, channels: 2), 16)
    roundtrip(AE::SampleBuffer.silence(10_000, 1, 48_000), 16)
    roundtrip(SpecSignals.noise(4096 * 2 + 1, rate: 11_025), 20)
    roundtrip(SpecSignals.noise(3_000, rate: 22_050), 8)
    roundtrip(SpecSignals.noise(5_000, channels: 3), 12, block_size: 1152, max_lpc_order: 12)
  end

  it "shifts out wasted bits" do
    # 16-bit values stored at 24 bits leave 8 zero low bits.
    buffer = AE::SampleBuffer.from_interleaved(
      Slice(Float32).new(6000) { |i| ((i * 37 % 2000) - 1000) / 32768_f32 }, 1, 48_000)
    roundtrip(buffer, 24)
    AE::Flac.encode(buffer, 24).size.should be < AE::Flac.encode(SpecSignals.noise(6000, amplitude: 0.03_f32), 24).size
  end

  it "decodes identically to the audio shard's reference decoder (dr_flac)" do
    buffer = SpecSignals.join(SpecSignals.sine(1000.0, 0.3, channels: 2), SpecSignals.noise(2_000, channels: 2))
    bytes = AE::Flac.encode(buffer, 16)
    reference = Garnet::Audio::Sound.decode(bytes, 48_000)
    reference.frames.should eq buffer.frames
    ours = AE::Flac.decode(bytes).to_buffer
    mixer = Garnet::Audio::Mixer.new(48_000)
    mixer.play(reference)
    rendered = Slice(Float32).new(buffer.frames * 2)
    mixer.render(rendered)
    rendered.should eq ours.read
  end

  it "rejects corrupt streams" do
    bytes = AE::Flac.encode(SpecSignals.noise(5_000), 16).dup
    bytes[bytes.size - 100] ^= 0x55_u8
    expect_raises(AE::Error, /CRC|MD5|sync|end of data/) { AE::Flac.decode(bytes) }
    expect_raises(AE::Error, /Not a FLAC/) { AE::Flac.decode(Bytes.new(50)) }
  end
end

describe AE::Wav do
  it "round-trips integer and float formats with any channel count" do
    buffer = SpecSignals.noise(3_000, channels: 3, rate: 44_100)
    {AE::SampleFormat::Int16, AE::SampleFormat::Int24, AE::SampleFormat::Int32}.each do |format|
      decoded = AE::Wav.decode(AE::Wav.encode(buffer, format))
      decoded.channels.should eq 3
      decoded.sample_rate.should eq 44_100
      decoded.read.to_a.should eq buffer.read.to_a.map { |sample| AE::Pcm.dequantize(AE::Pcm.quantize(sample, format.bits), format.bits) }
    end
    AE::Wav.decode(AE::Wav.encode(buffer, AE::SampleFormat::Float32)).same_samples?(buffer).should be_true
  end

  it "writes files the audio shard can read" do
    buffer = SpecSignals.noise(1_000, channels: 2)
    sound = Garnet::Audio::Sound.decode(AE::Wav.encode(buffer, AE::SampleFormat::Int16), 48_000)
    sound.frames.should eq 1_000
  end

  it "saves FLAC and WAV atomically and loads them back" do
    dir = File.tempname("audio-edit-spec")
    Dir.mkdir_p(dir)
    begin
      buffer = SpecSignals.noise(2_000, channels: 2)
      AE::AudioFile.save(File.join(dir, "a.flac"), buffer, bits: 16)
      AE::AudioFile.save(File.join(dir, "b.wav"), buffer, format: AE::SampleFormat::Float32)
      Dir.children(dir).sort.should eq ["a.flac", "b.wav"]
      AE::AudioFile.load(File.join(dir, "b.wav")).same_samples?(buffer).should be_true
      AE::AudioFile.load(File.join(dir, "a.flac")).frames.should eq 2_000
      expect_raises(AE::Error, /Unsupported output/) { AE::AudioFile.save(File.join(dir, "c.ogg"), buffer) }
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
