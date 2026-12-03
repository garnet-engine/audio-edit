require "./spec_helper"

private def registry : AE::OpRegistry
  AE::OpRegistry.standard
end

private def run(buffer : AE::SampleBuffer, *ops : String, clipboard : AE::SampleBuffer? = nil) : AE::SampleBuffer
  reg = registry
  context = AE::RenderContext.new(->(name : String) { raise AE::Error.new("no take #{name}", "unknown_take") }, clipboard)
  ops.each_with_index { |op, index| buffer = reg.parse(JSON.parse(op), "/edits/#{index}").apply(buffer, context) }
  buffer
end

private def ramp(frames : Int32, channels : Int32 = 1) : AE::SampleBuffer
  AE::SampleBuffer.from_interleaved(Slice(Float32).new(frames * channels) { |i| (i // channels + 1) / 1024_f32 }, channels, 48_000)
end

describe AE::OpRegistry do
  it "parses ops, rejecting unknown ops and fields with paths" do
    error = expect_raises(AE::Error) { registry.parse(JSON.parse(%({"op": "explode"})), "/edits/2") }
    error.code.should eq "invalid_op"
    error.path.should eq "/edits/2/op"
    error = expect_raises(AE::Error) { registry.parse(JSON.parse(%({"op": "gain", "db": 3, "volume": 1})), "/edits/0") }
    error.path.should eq "/edits/0/volume"
    error = expect_raises(AE::Error) { registry.parse(JSON.parse(%({"op": "gain"})), "") }
    error.path.should eq "/db"
    expect_raises(AE::Error, /exactly one/) { registry.parse(JSON.parse(%({"op": "normalize", "peak_db": -1, "lufs": -16}))) }
    expect_raises(AE::Error, /end must be >= start/) { registry.parse(JSON.parse(%({"op": "trim", "start": 10, "end": 5}))) }
  end

  it "reports positions outside the buffer when applied" do
    error = expect_raises(AE::Error) { run(ramp(100), %({"op": "trim", "start": 0, "end": 101})) }
    error.code.should eq "out_of_range"
    error.path.should eq "/edits/0/end"
  end

  it "publishes a JSON Schema for every op" do
    names = registry.schema["oneOf"].as_a.map(&.["properties"]["op"]["const"].as_s)
    names.should eq registry.names
    names.should contain "pitch_shift"
  end
end

describe "edit ops" do
  it "trims, deletes, inserts silence and silences ranges" do
    buffer = ramp(100)
    run(buffer, %({"op": "trim", "start": 10, "end": 20})).read.to_a.should eq buffer.read(10, 10).to_a
    run(buffer, %({"op": "delete", "start": 10, "end": 90})).frames.should eq 20
    padded = run(buffer, %({"op": "insert_silence", "at": 50, "length": 5}))
    padded.frames.should eq 105
    padded.read(50, 5).all?(&.zero?).should be_true
    padded.sample(55, 0).should eq buffer.sample(50, 0)
    run(buffer, %({"op": "silence", "start": 0, "end": 10})).stats(0, 0, 10).peak.should eq 0_f32
  end

  it "cuts, copies and pastes through the clipboard" do
    buffer = ramp(100)
    moved = run(buffer, %({"op": "cut", "start": 0, "end": 10}), %({"op": "paste", "at": 90}))
    moved.frames.should eq 100
    moved.read(90, 10).should eq buffer.read(0, 10)
    doubled = run(buffer, %({"op": "copy", "start": 0, "end": 10}), %({"op": "paste", "at": 0}))
    doubled.read(0, 10).should eq doubled.read(10, 10)
    over = run(buffer, %({"op": "copy", "start": 0, "end": 10}), %({"op": "paste", "at": 95, "overwrite": true}))
    over.frames.should eq 105
    over.read(95, 10).should eq buffer.read(0, 10)
    expect_raises(AE::Error, /needs an earlier cut/) { run(buffer, %({"op": "paste", "at": 0})) }
  end

  it "applies gain, polarity and peak or loudness normalization" do
    buffer = SpecSignals.sine(1000.0, 1.0, amplitude: 0.25)
    run(buffer, %({"op": "gain", "db": 6.0206})).peak.should be_close(0.5, 1e-4)
    run(buffer, %({"op": "invert"})).sample(10, 0).should eq -buffer.sample(10, 0)
    run(buffer, %({"op": "normalize", "peak_db": -1})).peak.to_f64.should be_close(AE.db_to_gain(-1.0), 1e-4)
    AE::Loudness.integrated(run(buffer, %({"op": "normalize", "lufs": -16}))).should be_close(-16.0, 0.05)
    true_peak = run(buffer, %({"op": "normalize", "peak_db": -1, "true_peak": true}))
    AE.gain_to_db(AE::TruePeak.measure(true_peak)).should be_close(-1.0, 0.01)
    silence = AE::SampleBuffer.silence(100, 1, 48_000)
    run(silence, %({"op": "normalize", "peak_db": 0})).should be silence
  end

  it "fades with curve shapes" do
    flat = AE::SampleBuffer.silence(1_000, 2, 48_000).map { |chunk, _first| chunk.fill(1_f32) }
    faded = run(flat, %({"op": "fade_in", "length": 100, "curve": "linear"}))
    faded.sample(0, 1).should be_close(0.005, 1e-6)
    faded.sample(99, 0).should be_close(0.995, 1e-6)
    faded.sample(100, 0).should eq 1_f32
    out = run(flat, %({"op": "fade_out", "length": 100, "curve": "exponential"}))
    out.sample(899, 0).should eq 1_f32
    out.sample(999, 0).should be_close(0.005 ** 2, 1e-6)
    out.sample(950, 0).should be < 0.3_f32
    expect_raises(AE::Error) { run(flat, %({"op": "fade_out", "end": 50, "length": 100})) }
  end

  it "crossfades across a removed range without a step" do
    buffer = SpecSignals.join(AE::SampleBuffer.silence(1_000, 1, 48_000).map { |chunk, _first| chunk.fill(1_f32) },
      AE::SampleBuffer.silence(1_000, 1, 48_000).map { |chunk, _first| chunk.fill(-1_f32) })
    joined = run(buffer, %({"op": "crossfade", "start": 900, "end": 1100, "length": 100, "curve": "linear"}))
    joined.frames.should eq 1_800
    joined.sample(849, 0).should eq 1_f32
    joined.sample(900, 0).should be_close(0.0, 0.02)
    joined.sample(950, 0).should eq -1_f32
    samples = joined.read
    (1...samples.size).max_of { |i| (samples[i] - samples[i - 1]).abs }.should be < 0.03_f32
    expect_raises(AE::Error, /needs/) { run(buffer, %({"op": "crossfade", "start": 10, "end": 20, "length": 100})) }
  end

  it "reverses ranges (twice is the identity)" do
    buffer = ramp(50, 2)
    reversed = run(buffer, %({"op": "reverse", "start": 10, "end": 20}))
    reversed.sample(10, 0).should eq buffer.sample(19, 0)
    reversed.sample(10, 1).should eq buffer.sample(19, 1)
    run(reversed, %({"op": "reverse", "start": 10, "end": 20})).same_samples?(buffer).should be_true
  end

  it "resamples, varispeeds and converts channels" do
    buffer = SpecSignals.sine(1000.0, 0.5, channels: 2)
    resampled = run(buffer, %({"op": "resample", "rate": 32000, "quality": "fast"}))
    resampled.sample_rate.should eq 32_000
    resampled.frames.should eq 16_000
    up = run(buffer, %({"op": "varispeed", "semitones": 12}))
    up.frames.should eq 12_000
    SpecSignals.dominant_frequency(up, 4096).should be_close(2000.0, 12.0)
    run(buffer, %({"op": "convert_channels", "channels": 1})).channels.should eq 1
    swapped = run(ramp(4, 2), %({"op": "convert_channels", "channels": 2, "matrix": [[0, 1], [1, 0]]}))
    swapped.channels.should eq 2
    expect_raises(AE::Error) { run(buffer, %({"op": "convert_channels", "channels": 2, "matrix": [[1]]})) }
  end

  it "stretches time and shifts pitch independently" do
    buffer = SpecSignals.sine(440.0, 1.0)
    stretched = run(buffer, %({"op": "time_stretch", "ratio": 0.8}))
    stretched.frames.should eq 38_400
    SpecSignals.dominant_frequency(stretched).should be_close(440.0, 6.0)
    shifted = run(buffer, %({"op": "pitch_shift", "semitones": 7}))
    shifted.frames.should eq 48_000
    SpecSignals.dominant_frequency(shifted).should be_close(440.0 * 2.0 ** (7 / 12.0), 8.0)
    partial = run(buffer, %({"op": "time_stretch", "ratio": 2, "start": 0, "end": 4800}))
    partial.frames.should eq 48_000 + 4_800
  end

  it "runs effect chains, DC removal, noise gates and silence trimming" do
    noise = SpecSignals.noise(9_600)
    filtered = run(noise, %({"op": "effects", "chain": [{"type": "lowpass", "cutoff_hz": 300}]}))
    filtered.stats(0).rms.should be < noise.stats(0).rms * 0.5
    run(noise, %({"op": "effects", "chain": [{"type": "reverb"}], "tail": true})).frames.should be > 9_600
    expect_raises(AE::Error, /Unknown effect type/) { run(noise, %({"op": "effects", "chain": [{"type": "warp"}]})) }
    offset = noise.map { |chunk, _first| chunk.map! { |sample| sample * 0.1_f32 + 0.2_f32 } }
    AE::Analysis.channel_stats(run(offset, %({"op": "dc_remove"})))[0].dc_offset.abs.should be < 1e-6
    gated = run(SpecSignals.noise(48_000, amplitude: 0.0005_f32), %({"op": "noise_gate", "threshold_db": -40}))
    gated.stats(0, 24_000, 24_000).peak.should be < 0.00001_f32
    padded = SpecSignals.join(AE::SampleBuffer.silence(4_800, 1, 48_000), noise, AE::SampleBuffer.silence(4_800, 1, 48_000))
    trimmed = run(padded, %({"op": "trim_silence", "threshold_db": -60, "pad_ms": 10}))
    trimmed.frames.should be_close(9_600 + 960, 4)
  end
end
