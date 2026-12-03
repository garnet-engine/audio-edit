require "./spec_helper"

describe AE::Analysis do
  it "finds the nearest zero crossing, honoring direction" do
    buffer = SpecSignals.sine(100.0, 0.1) # crossings every 240 frames
    AE::Analysis.nearest_zero_crossing(buffer, 230).should eq 240
    AE::Analysis.nearest_zero_crossing(buffer, 250).should eq 240
    AE::Analysis.nearest_zero_crossing(buffer, 250, crossing: :rising).should eq 480
    AE::Analysis.nearest_zero_crossing(buffer, 230, crossing: :falling).should eq 240
    AE::Analysis.nearest_zero_crossing(AE::SampleBuffer.silence(10, 1, 48_000).map { |chunk, _first| chunk.fill(0.5_f32) }, 5).should eq 5
  end

  it "detects silences and the audible range" do
    buffer = SpecSignals.join(AE::SampleBuffer.silence(4_800, 1, 48_000), SpecSignals.noise(9_600),
      AE::SampleBuffer.silence(2_400, 1, 48_000), SpecSignals.noise(4_800, seed: 3), AE::SampleBuffer.silence(9_600, 1, 48_000))
    silences = AE::Analysis.silences(buffer, -50.0, 0.04)
    silences.should eq [AE::FrameRange.new(0, 4_800), AE::FrameRange.new(14_400, 16_800), AE::FrameRange.new(21_600, 31_200)]
    AE::Analysis.silences(buffer, -50.0, 0.1).size.should eq 2
    range = AE::Analysis.audible_range(buffer, -50.0)
    range.start.should eq 4_800
    range.end.should be_close(21_600, 2)
    AE::Analysis.audible_range(buffer, -50.0, 0.01).start.should eq 4_320
  end

  it "detects onsets of hits in a recording" do
    hits = [4_800, 19_200, 36_000]
    buffer = AE::SampleBuffer.silence(48_000, 1, 48_000)
    hits.each do |hit|
      burst = SpecSignals.noise(2_400, seed: hit.to_u32).map do |chunk, first|
        chunk.size.times { |i| chunk[i] *= (1.0 - (first + i) / 2_400.0).to_f32 }
      end
      buffer = buffer.replace(hit, 2_400, burst)
    end
    onsets = AE::Analysis.onsets(buffer)
    onsets.size.should eq 3
    onsets.zip(hits).each { |found, hit| (hit - found).should be >= 0; (hit - found).should be <= 512 }
  end

  it "reports per-channel peak, RMS and DC offset" do
    buffer = AE::SampleBuffer.silence(1_000, 2, 48_000).map do |chunk, _first|
      (chunk.size // 2).times { |i| chunk[i * 2] = 0.25_f32 }
    end
    stats = AE::Analysis.channel_stats(buffer)
    stats[0].dc_offset.should be_close(0.25, 1e-9)
    stats[0].peak_db.should be_close(-12.04, 0.01)
    stats[1].rms_db.should eq -Float64::INFINITY
  end
end

describe AE::Spectrogram do
  it "places a sine in the right bin at about 0 dBFS for full scale" do
    buffer = SpecSignals.sine(3_000.0, 0.5, amplitude: 1.0)
    spectrogram = AE::Spectrogram.compute(buffer, fft_size: 2048, hop: 512)
    spectrogram.columns.should eq (buffer.frames + 511) // 512
    column = spectrogram.columns // 2
    peak = spectrogram.peak_bin(column)
    spectrogram.bin_frequency(peak).should be_close(3_000.0, 48_000 / 2048)
    spectrogram.magnitude_db(column, peak).should be_close(0.0, 1.5)
    spectrogram.column(column).size.should eq 1025
    spectrogram.magnitude_db(column, 900).should be < -60
  end

  it "computes only the requested range" do
    buffer = SpecSignals.sine(1_000.0, 1.0)
    spectrogram = AE::Spectrogram.compute(buffer, 24_000, 4_800, fft_size: 512, hop: 480)
    spectrogram.columns.should eq 10
    spectrogram.column_frame(3).should eq 24_000 + 3 * 480
  end
end
