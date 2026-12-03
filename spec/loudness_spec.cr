require "./spec_helper"

# A stereo 1 kHz sine whose per-channel peak is *dbfs* (EBU Tech 3341 levels).
private def tone(dbfs : Float64, seconds : Float64, rate : Int32 = 48_000) : AE::SampleBuffer
  SpecSignals.sine(1000.0, seconds, rate, AE.db_to_gain(dbfs), channels: 2)
end

describe AE::Loudness do
  # Reference values and tolerances from EBU Tech 3341 (v4) and Tech 3342.
  it "measures EBU Tech 3341 test 1: -23 dBFS stereo sine is -23.0 LUFS (M, S and I)" do
    report = AE::Loudness.measure(tone(-23.0, 20.0))
    report.integrated.should be_close(-23.0, 0.1)
    report.short_term_max.should be_close(-23.0, 0.1)
    report.momentary_max.should be_close(-23.0, 0.1)
  end

  it "measures EBU Tech 3341 test 2: -33 dBFS is -33.0 LUFS" do
    AE::Loudness.integrated(tone(-33.0, 20.0)).should be_close(-33.0, 0.1)
  end

  it "applies the relative gate (EBU Tech 3341 test 3: -36/-23/-36 dBFS is -23.0 LUFS)" do
    signal = SpecSignals.join(tone(-36.0, 10.0), tone(-23.0, 60.0), tone(-36.0, 10.0))
    AE::Loudness.integrated(signal).should be_close(-23.0, 0.1)
  end

  it "applies the absolute gate (EBU Tech 3341 test 4: -72/-36/-23/-36/-72 dBFS is -23.0 LUFS)" do
    signal = SpecSignals.join(tone(-72.0, 10.0), tone(-36.0, 10.0), tone(-23.0, 60.0), tone(-36.0, 10.0), tone(-72.0, 10.0))
    AE::Loudness.integrated(signal).should be_close(-23.0, 0.1)
  end

  it "measures EBU Tech 3341 test 5: -26/-20/-26 dBFS is -23.0 LUFS" do
    signal = SpecSignals.join(tone(-26.0, 20.0), tone(-20.0, 20.1), tone(-26.0, 20.0))
    AE::Loudness.integrated(signal).should be_close(-23.0, 0.1)
  end

  it "is independent of the sample rate" do
    AE::Loudness.integrated(tone(-23.0, 20.0, 44_100)).should be_close(-23.0, 0.1)
  end

  it "measures loudness range (EBU Tech 3342 tests 1 and 2)" do
    AE::Loudness.measure(SpecSignals.join(tone(-20.0, 20.0), tone(-30.0, 20.0))).range.should be_close(10.0, 1.0)
    AE::Loudness.measure(SpecSignals.join(tone(-20.0, 20.0), tone(-15.0, 20.0))).range.should be_close(5.0, 1.0)
  end

  it "reports silence and short buffers as -infinity" do
    AE::Loudness.integrated(AE::SampleBuffer.silence(48_000, 2, 48_000)).should eq -Float64::INFINITY
    AE::Loudness.integrated(tone(-20.0, 0.2)).should eq -Float64::INFINITY
  end

  it "ignores the LFE channel of 5.1" do
    weights = AE::Loudness.default_weights(6)
    weights[3].should eq 0.0
    weights[4].should eq 1.41
  end
end

describe AE::TruePeak do
  it "finds inter-sample peaks (EBU Tech 3341 test 16: fs/4 sine, 45° phase, 0.5 FS)" do
    signal = SpecSignals.sine(12_000.0, 2.0, 48_000, 0.5, channels: 2, phase: Math::PI / 4)
    report = AE::Loudness.measure(signal)
    report.sample_peak_db.should be_close(-9.03, 0.05)
    report.true_peak_db.should be >= -6.4
    report.true_peak_db.should be <= -5.8
  end

  it "matches the sample peak for in-phase samples (EBU Tech 3341 test 15)" do
    signal = SpecSignals.sine(12_000.0, 2.0, 48_000, 0.5, channels: 2, phase: Math::PI / 2)
    AE::Loudness.measure(signal).true_peak_db.should be_close(-6.0, 0.2)
  end
end
