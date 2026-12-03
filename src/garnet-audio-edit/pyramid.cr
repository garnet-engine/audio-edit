module Garnet::AudioEdit
  # One drawable column of a waveform: the exact min, max and RMS of the
  # samples it covers on one channel.
  record PeakColumn, min : Float32, max : Float32, rms : Float32 do
    def self.from(stats : RangeStats) : PeakColumn
      return new(0_f32, 0_f32, 0_f32) if stats.empty?
      new(stats.min, stats.max, stats.rms.to_f32)
    end
  end

  # Multi-resolution min/max/RMS pyramid over a `SampleBuffer`, for drawing
  # waveforms at any zoom.
  #
  # The fine levels live inside each `Block` (a segment tree over
  # `SUMMARY_BUCKET`-frame buckets, built once per block and shared by every
  # buffer that shares the block), and this class adds a segment tree over
  # block totals. A column query is exact (identical to scanning the
  # samples) and costs O(log blocks + log buckets) plus at most two partial
  # buckets, whatever the zoom. Building one after an edit only summarizes
  # the blocks the edit created.
  class PeakPyramid
    getter buffer : SampleBuffer
    @size : Int32
    @min : Slice(Float32)
    @max : Slice(Float32)
    @squares : Slice(Float64)
    @counts : Slice(Int64)

    def initialize(@buffer : SampleBuffer)
      blocks = @buffer.blocks
      size = 1
      while size < blocks.size
        size *= 2
      end
      @size = size
      channels = @buffer.channels
      @min = Slice(Float32).new(2 * size * channels, Float32::INFINITY)
      @max = Slice(Float32).new(2 * size * channels, -Float32::INFINITY)
      @squares = Slice(Float64).new(2 * size * channels, 0.0)
      @counts = Slice(Int64).new(2 * size, 0_i64)
      blocks.each_with_index do |block, index|
        summary = block.summary
        @counts[size + index] = block.frames.to_i64
        channels.times do |channel|
          stats = summary.total(channel)
          node = (size + index) * channels + channel
          @min[node] = stats.min
          @max[node] = stats.max
          @squares[node] = stats.sum_squares
        end
      end
      (size - 1).downto(1) do |index|
        @counts[index] = @counts[2 * index] + @counts[2 * index + 1]
        channels.times do |channel|
          node = index * channels + channel
          left = 2 * index * channels + channel
          right = (2 * index + 1) * channels + channel
          @min[node] = {@min[left], @min[right]}.min
          @max[node] = {@max[left], @max[right]}.max
          @squares[node] = @squares[left] + @squares[right]
        end
      end
    end

    # Exact stats on *channel* for frames `[first, last)`.
    def stats(channel : Int32, first : Int32, last : Int32) : RangeStats
      raise IndexError.new("Channel #{channel} out of range") unless 0 <= channel < @buffer.channels
      first = first.clamp(0, @buffer.frames)
      last = last.clamp(first, @buffer.frames)
      return RangeStats::EMPTY if first >= last
      blocks = @buffer.blocks
      first_block = @buffer.block_index(first)
      last_block = @buffer.block_index(last - 1)
      starts = @buffer.block_start(first_block)
      if first_block == last_block
        return blocks[first_block].summary.query(channel, first - starts, last - starts)
      end
      stats = blocks[first_block].summary.query(channel, first - starts, blocks[first_block].frames)
      if last_block > first_block + 1
        stats = stats.merge(tree_stats(channel, first_block + 1, last_block))
      end
      last_start = @buffer.block_start(last_block)
      stats.merge(blocks[last_block].summary.query(channel, 0, last - last_start))
    end

    # *count* columns on *channel*, column `i` covering frames
    # `[start + i * frames_per_column, start + (i + 1) * frames_per_column)`
    # (fractional widths round to whole frames). Columns past the end are
    # flat zeros.
    def columns(channel : Int32, start : Float64, frames_per_column : Float64, count : Int32) : Array(PeakColumn)
      raise ArgumentError.new("frames_per_column must be > 0") unless frames_per_column > 0.0 && frames_per_column.finite?
      Array(PeakColumn).new(count) do |index|
        first = (start + index * frames_per_column).floor.to_i64
        last = {(start + (index + 1) * frames_per_column).floor.to_i64, first + 1}.max
        if last <= 0 || first >= @buffer.frames
          PeakColumn.new(0_f32, 0_f32, 0_f32)
        else
          PeakColumn.from(stats(channel, first.clamp(0, Int32::MAX).to_i32, last.clamp(0, Int32::MAX).to_i32))
        end
      end
    end

    private def tree_stats(channel : Int32, first : Int32, last : Int32) : RangeStats
      channels = @buffer.channels
      lo = Float32::INFINITY
      hi = -Float32::INFINITY
      squares = 0.0
      count = 0_i64
      left = first + @size
      right = last + @size
      while left < right
        if left.odd?
          node = left * channels + channel
          lo = {lo, @min[node]}.min
          hi = {hi, @max[node]}.max
          squares += @squares[node]
          count += @counts[left]
          left += 1
        end
        if right.odd?
          right -= 1
          node = right * channels + channel
          lo = {lo, @min[node]}.min
          hi = {hi, @max[node]}.max
          squares += @squares[node]
          count += @counts[right]
        end
        left //= 2
        right //= 2
      end
      RangeStats.new(lo, hi, squares, count)
    end
  end
end
