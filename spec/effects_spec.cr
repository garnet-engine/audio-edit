require "./spec_helper"

describe AE::EffectRegistry do
  it "creates built-in effects from JSON and serializes them back" do
    effects = AE::EffectRegistry.standard
    effects.types.should contain "highpass"
    effects.types.should contain "noise_gate"
    effect = effects.create(JSON.parse(%({"type": "highpass", "cutoff_hz": 80})))
    effect.type.should eq "highpass"
    effect.to_any["cutoff_hz"].as_f.should eq 80.0
    effect.to_any["q"].as_f.should be_close(0.7071, 1e-3)
  end

  it "reports bad effects with a path" do
    effects = AE::EffectRegistry.standard
    error = expect_raises(AE::Error) { effects.chain(JSON.parse(%([{"type": "gain", "db": 6}, {"type": "lowpass", "cutoff_hz": 1}])), "/chain") }
    error.code.should eq "out_of_range"
    error.path.should eq "/chain/1/cutoff_hz"
    expect_raises(AE::Error, /Unknown effect type/) { effects.create(JSON.parse(%({"type": "chorus"}))) }
    expect_raises(AE::Error, /Unknown gain parameter/) { effects.create(JSON.parse(%({"type": "gain", "volume": 1}))) }
  end

  it "keeps registries independent (no shared global table)" do
    a = AE::EffectRegistry.standard
    b = AE::EffectRegistry.standard
    a.register("silence_all", "Test", {} of String => JSON::Any) { AE::GainEffect.new(-120.0).as(AE::AudioEffect) }
    a.types.should contain "silence_all"
    b.types.should_not contain "silence_all"
  end

  it "publishes a JSON Schema per effect type" do
    schema = AE::EffectRegistry.standard.schema
    entries = schema["oneOf"].as_a
    entries.size.should eq AE::EffectRegistry.standard.types.size
    reverb = entries.find! { |entry| entry["properties"]["type"]["const"] == "reverb" }
    reverb["properties"]["room_size"]["maximum"].as_f.should eq 1.0
  end
end

describe AE::AudioEffect do
  it "runs the audio shard's stereo DSP on mono and multichannel buffers" do
    effects = AE::EffectRegistry.standard
    json = JSON.parse(%({"type": "lowpass", "cutoff_hz": 500}))
    mono = SpecSignals.noise(4_000)
    stereo = AE::ChannelMap.convert(mono, 2)
    mono_out = effects.chain(JSON::Any.new([json])).render(mono)
    stereo_out = effects.chain(JSON::Any.new([json])).render(stereo)
    mono_out.read_channel(0).should eq stereo_out.read_channel(0)
    five = AE::ChannelMap.convert(mono, 5)
    five_out = effects.chain(JSON::Any.new([json])).render(five)
    five_out.read_channel(4).should eq mono_out.read_channel(0)
    mono_out.stats(0).rms.should be < mono.stats(0).rms
  end

  it "extends the buffer by the chain's tail when asked" do
    effects = AE::EffectRegistry.standard
    chain = effects.chain(JSON.parse(%([{"type": "delay", "delay_ms": 100, "feedback": 0.5, "mix": 0.5}])))
    buffer = SpecSignals.noise(4_800)
    chain.render(buffer).frames.should eq 4_800
    tailed = chain.render(buffer, tail: true)
    tailed.frames.should be > 4_800 + 4_800
    tailed.stats(0, 4_800 + 100, 4_000).peak.should be > 0.01_f32
    # A mid-buffer range is cut at its end.
    chain.render(buffer, 0, 2_400, tail: true).frames.should eq 4_800
  end

  it "plays on a live mixer bus through LiveEffect with the same output" do
    effects = AE::EffectRegistry.standard
    json = JSON.parse(%({"type": "peaking", "cutoff_hz": 1000, "gain_db": 6, "q": 1}))
    buffer = SpecSignals.noise(2_048, channels: 2)
    offline = effects.chain(JSON::Any.new([json])).render(buffer)
    live = AE::LiveEffect.new(effects.create(json))
    samples = buffer.read
    live.process(samples, 48_000)
    samples.should eq offline.read
    live.should be_a(Garnet::Audio::Effect)
  end

  it "gates quiet passages and blocks DC" do
    effects = AE::EffectRegistry.standard
    loud = SpecSignals.sine(200.0, 0.2, amplitude: 0.5)
    quiet = SpecSignals.noise(9_600, amplitude: 0.001_f32)
    gated = effects.chain(JSON.parse(%([{"type": "noise_gate", "threshold_db": -40}]))).render(SpecSignals.join(loud, quiet))
    gated.stats(0, 9_600 + 8_000, 1_600).peak.should be < 0.0001_f32
    gated.stats(0, 1_000, 5_000).peak.should be_close(0.5, 0.01)
    offset = AE::SampleBuffer.silence(48_000, 1, 48_000).map { |chunk, _first| chunk.fill(0.3_f32) }
    blocked = effects.chain(JSON.parse(%([{"type": "dc_blocker", "cutoff_hz": 20}]))).render(offset)
    blocked.stats(0, 40_000, 8_000).peak.should be < 0.001_f32
  end

  it "applies EQ bands in order" do
    effects = AE::EffectRegistry.standard
    eq = effects.create(JSON.parse(%({"type": "eq", "bands": [{"type": "lowshelf", "cutoff_hz": 200, "gain_db": -6}, {"type": "highshelf", "cutoff_hz": 5000, "gain_db": 3}]})))
    eq.as(AE::EqEffect).bands.size.should eq 2
    eq.to_any["bands"].as_a.size.should eq 2
  end
end
