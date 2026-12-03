require "./spec_helper"

private def brute(buffer : AE::SampleBuffer, channel : Int32, first : Int32, last : Int32) : AE::PeakColumn
  samples = buffer.read_channel(channel, first, last - first)
  AE::PeakColumn.new(samples.min, samples.max, Math.sqrt(samples.sum { |sample| sample.to_f64 * sample } / samples.size).to_f32)
end

describe AE::PeakPyramid do
  it "matches a brute-force scan for random ranges over fragmented blocks" do
    buffer = SpecSignals.noise(60_000, channels: 2)
    # Fragment the block layout with edits.
    buffer = buffer.delete(5_000, 333).insert(17_001, SpecSignals.noise(1_234, channels: 2, seed: 7)).delete(40_000, 4_100)
    pyramid = AE::PeakPyramid.new(buffer)
    random = Random.new(42)
    200.times do
      first = random.rand(buffer.frames - 1)
      last = random.rand(first + 1..buffer.frames)
      channel = random.rand(2)
      expected = brute(buffer, channel, first, last)
      stats = pyramid.stats(channel, first, last)
      stats.min.should eq expected.min
      stats.max.should eq expected.max
      stats.count.should eq last - first
      stats.rms.should be_close(expected.rms, 1e-6)
    end
  end

  it "returns drawable columns at any zoom, flat past the end" do
    buffer = SpecSignals.sine(100.0, 1.0, amplitude: 0.8)
    pyramid = AE::PeakPyramid.new(buffer)
    columns = pyramid.columns(0, 0.0, 480.0, 101)
    columns.size.should eq 101
    columns[0].max.should be_close(0.8, 0.01)
    columns[0].min.should be_close(-0.8, 0.01)
    columns[0].rms.should be_close(0.8 / Math.sqrt(2), 0.01)
    columns[100].should eq AE::PeakColumn.new(0_f32, 0_f32, 0_f32)
    # Sub-sample zoom: each column covers one frame.
    fine = pyramid.columns(0, 10.0, 0.25, 8)
    fine[0].min.should eq buffer.sample(10, 0)
    fine[4].max.should eq buffer.sample(11, 0)
  end

  it "reuses block summaries shared between buffers" do
    buffer = SpecSignals.noise(4096 * 3)
    AE::PeakPyramid.new(buffer)
    edited = buffer.map(5000, 1) { |chunk, _first| chunk[0] = 1_f32 }
    edited.blocks[0].summary.should be buffer.blocks[0].summary
    AE::PeakPyramid.new(edited).stats(0, 0, edited.frames).max.should eq 1_f32
  end

  it "handles empty buffers" do
    pyramid = AE::PeakPyramid.new(AE::SampleBuffer.new(1, 48_000))
    pyramid.stats(0, 0, 10).empty?.should be_true
    pyramid.columns(0, 0.0, 10.0, 2).should eq [AE::PeakColumn.new(0_f32, 0_f32, 0_f32)] * 2
  end
end
