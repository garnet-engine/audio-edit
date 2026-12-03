require "./spec_helper"

describe AE::FFT do
  it "matches a direct DFT and inverts" do
    size = 64
    re = Slice(Float64).new(size) { |i| Math.sin(i * 0.3) + (i % 5) * 0.1 }
    im = Slice(Float64).new(size, 0.0)
    original = re.dup
    fft = AE::FFT.new(size)
    fft.forward(re, im)
    size.times do |k|
      dr = 0.0
      di = 0.0
      size.times do |position|
        angle = -2.0 * Math::PI * k * position / size
        dr += original[position] * Math.cos(angle)
        di += original[position] * Math.sin(angle)
      end
      re[k].should be_close(dr, 1e-9)
      im[k].should be_close(di, 1e-9)
    end
    fft.inverse(re, im)
    size.times { |i| re[i].should be_close(original[i], 1e-12) }
    expect_raises(ArgumentError) { AE::FFT.new(100) }
  end
end

describe AE::Resampler do
  it "converts rates keeping pitch, level and duration" do
    buffer = SpecSignals.sine(1_000.0, 1.0, 48_000, 0.5)
    converted = AE::Resampler.convert(buffer, 44_100)
    converted.sample_rate.should eq 44_100
    converted.frames.should eq 44_100
    SpecSignals.dominant_frequency(converted).should be_close(1_000.0, 44_100 / 8192)
    converted.stats(0, 4_000, 30_000).max.should be_close(0.5, 0.005)
  end

  it "filters content above the new Nyquist instead of aliasing" do
    buffer = SpecSignals.sine(15_000.0, 0.5, 48_000, 0.5)
    down = AE::Resampler.convert(buffer, 16_000, AE::Resampler::Quality::Good)
    AE.gain_to_db(down.stats(0, 1_000, 6_000).peak.to_f64).should be < -60.0
    fast = AE::Resampler.convert(buffer, 16_000, AE::Resampler::Quality::Fast)
    AE.gain_to_db(fast.stats(0, 1_000, 6_000).peak.to_f64).should be < -30.0
  end

  it "is deterministic" do
    buffer = SpecSignals.noise(10_000, channels: 2)
    AE::Resampler.convert(buffer, 22_050).checksum.should eq AE::Resampler.convert(buffer, 22_050).checksum
  end
end

describe AE::Wsola do
  it "stretches duration keeping pitch" do
    buffer = SpecSignals.sine(440.0, 1.0, 48_000, 0.5)
    output = AE::Wsola.stretch(buffer.read, 1, 48_000, 1.5)
    stretched = AE::SampleBuffer.from_interleaved(output, 1, 48_000)
    stretched.frames.should eq 72_000
    SpecSignals.dominant_frequency(stretched).should be_close(440.0, 48_000 / 8192 * 1.01)
    stretched.stats(0, 10_000, 50_000).max.should be_close(0.5, 0.06)
    expect_raises(ArgumentError) { AE::Wsola.stretch(buffer.read, 1, 48_000, 8.0) }
  end

  it "keeps stereo channels aligned" do
    buffer = SpecSignals.sine(300.0, 0.5, channels: 2)
    output = AE::Wsola.stretch(buffer.read, 2, 48_000, 0.75)
    (output.size // 2).times { |frame| output[frame * 2].should eq output[frame * 2 + 1] }
  end
end

describe AE::ChannelMap do
  it "downmixes, upmixes and applies explicit matrices" do
    stereo = AE::SampleBuffer.from_channels([[1.0_f32, 0.5_f32], [0.0_f32, 0.5_f32]], 48_000)
    AE::ChannelMap.convert(stereo, 1).read.to_a.should eq [0.5_f32, 0.5_f32]
    mono = AE::SampleBuffer.from_channels([[0.25_f32]], 48_000)
    AE::ChannelMap.convert(mono, 3).read.to_a.should eq [0.25_f32, 0.25_f32, 0.25_f32]
    AE::ChannelMap.convert(stereo, 2, [[0.0, 1.0], [1.0, 0.0]]).read.to_a.should eq [0.0_f32, 1.0_f32, 0.5_f32, 0.5_f32]
    AE::ChannelMap.default_matrix(6, 2).should eq [[1.0 / 3, 0.0, 1.0 / 3, 0.0, 1.0 / 3, 0.0], [0.0, 1.0 / 3, 0.0, 1.0 / 3, 0.0, 1.0 / 3]]
    expect_raises(AE::Error) { AE::ChannelMap.convert(stereo, 1, [[1.0]]) }
  end
end

describe AE::FadeCurve do
  it "maps progress to gain for every shape" do
    AE::FadeCurve.values.each do |curve|
      curve.gain(0.0).should be_close(0.0, 1e-12)
      curve.gain(1.0).should be_close(1.0, 1e-12)
    end
    AE::FadeCurve::EqualPower.gain(0.5).should be_close(Math.sqrt(0.5), 1e-12)
    AE::FadeCurve::Exponential.gain(0.5).should eq 0.25
    AE::FadeCurve.from_json_name("s_curve").should eq AE::FadeCurve::SCurve
    expect_raises(AE::Error) { AE::FadeCurve.from_json_name("wobbly") }
  end
end
