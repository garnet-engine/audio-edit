require "./spec_helper"

describe AE::SampleBuffer do
  it "stores interleaved frames in blocks and reads them back" do
    buffer = SpecSignals.noise(10_000, channels: 2)
    buffer.frames.should eq 10_000
    buffer.blocks.map(&.frames).should eq [4096, 4096, 1808]
    buffer.read(4090, 10).size.should eq 20
    buffer.sample(4096, 1).should eq buffer.read(4096, 1)[1]
    buffer.read_channel(1, 5, 3).to_a.should eq [buffer.sample(5, 1), buffer.sample(6, 1), buffer.sample(7, 1)]
    buffer.duration.should be_close(10_000 / 48_000, 1e-12)
  end

  it "builds from planar channels and silence" do
    buffer = AE::SampleBuffer.from_channels([[0.1_f32, 0.2_f32], [0.3_f32, 0.4_f32]], 44_100)
    buffer.read.to_a.should eq [0.1_f32, 0.3_f32, 0.2_f32, 0.4_f32]
    buffer.read_mono.to_a.map(&.round(5)).should eq [0.2_f32, 0.3_f32]
    AE::SampleBuffer.silence(5000, 3, 48_000).peak.should eq 0_f32
  end

  it "shares untouched blocks on delete, insert and map (copy-on-write)" do
    buffer = SpecSignals.noise(4096 * 4)
    deleted = buffer.delete(100, 50)
    deleted.frames.should eq 4096 * 4 - 50
    deleted.blocks.last.should be buffer.blocks.last
    deleted.blocks[1].should be buffer.blocks[1]
    buffer.frames.should eq 4096 * 4 # original untouched

    mapped = buffer.map(5000, 10) { |chunk, _first| chunk.fill(0_f32) }
    mapped.blocks[0].should be buffer.blocks[0]
    mapped.blocks[1].should_not be buffer.blocks[1]
    mapped.blocks[2].should be buffer.blocks[2]
    mapped.sample(5005, 0).should eq 0_f32
    buffer.sample(5005, 0).should_not eq 0_f32

    inserted = buffer.insert(4096, SpecSignals.noise(10, seed: 9))
    inserted.blocks[0].should be buffer.blocks[0]
    inserted.blocks.last.should be buffer.blocks.last
  end

  it "keeps exact contents through edits and reverts by keeping the old buffer" do
    buffer = SpecSignals.noise(9000, channels: 2)
    original = buffer.read
    edited = buffer.delete(1000, 3000).insert(1000, buffer.slice(1000, 3000))
    edited.same_samples?(buffer).should be_true
    edited.checksum.should eq buffer.checksum
    buffer.read.should eq original
  end

  it "merges short blocks at seams so repeated edits do not fragment" do
    buffer = SpecSignals.noise(4096 * 3)
    50.times { |i| buffer = buffer.delete(1000 + i, 1).insert(2000, buffer.slice(1000, 1)) }
    buffer.blocks.size.should be <= 6
    buffer.compact.blocks.size.should eq 3
  end

  it "rejects out-of-range access and mismatched formats" do
    buffer = SpecSignals.noise(100)
    expect_raises(IndexError) { buffer.read(90, 20) }
    expect_raises(IndexError) { buffer.slice(-1, 2) }
    expect_raises(ArgumentError) { buffer.insert(0, SpecSignals.noise(10, channels: 2)) }
    expect_raises(ArgumentError) { AE::SampleBuffer.new(0, 48_000) }
  end

  it "reports exact per-channel stats from block summaries" do
    buffer = SpecSignals.noise(20_000, channels: 2).delete(333, 777)
    samples = buffer.read_channel(1, 1234, 9999)
    stats = buffer.stats(1, 1234, 9999)
    stats.min.should eq samples.min
    stats.max.should eq samples.max
    stats.rms.should be_close(Math.sqrt(samples.sum { |sample| sample.to_f64 * sample } / samples.size), 1e-9)
    buffer.peak.should eq buffer.read.max_of(&.abs)
  end

  it "keeps sample data in pointer-free allocations" do
    block = AE::Block.copy(Slice(Float32).new(8, 0.25_f32), 2)
    block.samples.read_only?.should be_true
    block.frames.should eq 4
  end
end
