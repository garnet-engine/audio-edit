module Garnet::AudioEdit
  # Frames per block in a `SampleBuffer`. Edits split and share blocks, so
  # blocks can be shorter, but never longer.
  BLOCK_FRAMES = 4096

  # Frames per bucket at the finest level of a block's `Summary`.
  SUMMARY_BUCKET = 64

  # Minimum, maximum and sum of squares over a run of samples on one channel.
  # Two stats over adjacent runs combine exactly with `#merge`.
  struct RangeStats
    getter min : Float32
    getter max : Float32
    getter sum_squares : Float64
    getter count : Int64

    EMPTY = new(Float32::INFINITY, -Float32::INFINITY, 0.0, 0_i64)

    def initialize(@min : Float32, @max : Float32, @sum_squares : Float64, @count : Int64)
    end

    def empty? : Bool
      @count == 0
    end

    def merge(other : RangeStats) : RangeStats
      RangeStats.new({@min, other.min}.min, {@max, other.max}.max, @sum_squares + other.sum_squares, @count + other.count)
    end

    def add(sample : Float32) : RangeStats
      RangeStats.new({@min, sample}.min, {@max, sample}.max, @sum_squares + sample.to_f64 * sample, @count + 1)
    end

    # Root mean square, or 0 for an empty run.
    def rms : Float64
      @count == 0 ? 0.0 : ::Math.sqrt(@sum_squares / @count)
    end

    # Largest absolute sample, or 0 for an empty run.
    def peak : Float32
      @count == 0 ? 0_f32 : {@min.abs, @max.abs}.max.to_f32
    end
  end

  # An immutable run of interleaved Float32 frames.
  #
  # Blocks never change after construction, which is what makes
  # `SampleBuffer` edits copy-on-write: an edit builds new blocks only where
  # samples change and shares the rest with the buffer it came from. Undo is
  # keeping the old buffer. Each block lazily builds a `Summary` the first
  # time a `PeakPyramid` reads it, so a shared block is summarized once.
  #
  # Samples live in a pointer-free allocation, which the conservative GC
  # never scans.
  class Block
    getter frames : Int32
    getter channels : Int32
    @data : Slice(Float32)
    @summary : Summary?

    # Takes ownership of *data*; callers must not keep a writable alias.
    protected def initialize(@data : Slice(Float32), @channels : Int32)
      @frames = @data.size // @channels
    end

    # Copies *data* (interleaved, `frames * channels` samples) into a new block.
    def self.copy(data : Slice(Float32), channels : Int32) : Block
      raise ArgumentError.new("Block data must hold whole frames") unless channels > 0 && data.size % channels == 0
      raise ArgumentError.new("Block exceeds #{BLOCK_FRAMES} frames") if data.size // channels > BLOCK_FRAMES
      new(data.dup, channels)
    end

    # Wraps *data* without copying. Only for slices nothing else writes to.
    def self.adopt(data : Slice(Float32), channels : Int32) : Block
      raise ArgumentError.new("Block data must hold whole frames") unless channels > 0 && data.size % channels == 0
      raise ArgumentError.new("Block exceeds #{BLOCK_FRAMES} frames") if data.size // channels > BLOCK_FRAMES
      new(data, channels)
    end

    # A block of *frames* zeroed frames.
    def self.silence(frames : Int32, channels : Int32) : Block
      new(Slice(Float32).new(frames * channels, 0_f32), channels)
    end

    # Read-only view of the interleaved samples.
    def samples : Slice(Float32)
      Slice.new(@data.to_unsafe, @data.size, read_only: true)
    end

    def [](frame : Int32, channel : Int32) : Float32
      @data[frame * @channels + channel]
    end

    # A new block holding frames `[start, start + count)`, sharing nothing.
    def slice(start : Int32, count : Int32) : Block
      return self if start == 0 && count == @frames
      Block.new(@data[start * @channels, count * @channels].dup, @channels)
    end

    # Lazily built per-channel segment tree over `SUMMARY_BUCKET`-frame buckets.
    def summary : Summary
      @summary ||= Summary.new(self)
    end

    protected def raw : Slice(Float32)
      @data
    end
  end

  # Per-channel min/max/sum-of-squares segment tree over a `Block`'s
  # `SUMMARY_BUCKET`-frame buckets, answering exact range queries in
  # O(log buckets) plus at most two partial buckets read from samples.
  class Summary
    getter buckets : Int32
    @size : Int32
    @min : Slice(Float32)
    @max : Slice(Float32)
    @squares : Slice(Float64)
    @block : Block

    def initialize(@block : Block)
      @buckets = (@block.frames + SUMMARY_BUCKET - 1) // SUMMARY_BUCKET
      size = 1
      while size < @buckets
        size *= 2
      end
      @size = size
      channels = @block.channels
      @min = Slice(Float32).new(2 * size * channels, Float32::INFINITY)
      @max = Slice(Float32).new(2 * size * channels, -Float32::INFINITY)
      @squares = Slice(Float64).new(2 * size * channels, 0.0)
      data = @block.raw
      @buckets.times do |bucket|
        first = bucket * SUMMARY_BUCKET
        last = {first + SUMMARY_BUCKET, @block.frames}.min
        channels.times do |channel|
          lo = Float32::INFINITY
          hi = -Float32::INFINITY
          squares = 0.0
          (first...last).each do |frame|
            sample = data[frame * channels + channel]
            lo = sample if sample < lo
            hi = sample if sample > hi
            squares += sample.to_f64 * sample
          end
          node = (size + bucket) * channels + channel
          @min[node] = lo
          @max[node] = hi
          @squares[node] = squares
        end
      end
      (size - 1).downto(1) do |index|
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

    # Stats for the whole block on *channel*.
    def total(channel : Int32) : RangeStats
      return RangeStats::EMPTY if @block.frames == 0
      RangeStats.new(@min[@block.channels + channel], @max[@block.channels + channel],
        @squares[@block.channels + channel], @block.frames.to_i64)
    end

    # Exact stats for frames `[first, last)` on *channel*.
    def query(channel : Int32, first : Int32, last : Int32) : RangeStats
      first = first.clamp(0, @block.frames)
      last = last.clamp(first, @block.frames)
      return RangeStats::EMPTY if first >= last
      return total(channel) if first == 0 && last == @block.frames
      stats = RangeStats::EMPTY
      bucket_first = (first + SUMMARY_BUCKET - 1) // SUMMARY_BUCKET
      bucket_last = last // SUMMARY_BUCKET
      if bucket_first >= bucket_last
        return raw_stats(channel, first, last)
      end
      stats = stats.merge(raw_stats(channel, first, bucket_first * SUMMARY_BUCKET))
      stats = stats.merge(tree_stats(channel, bucket_first, bucket_last))
      stats.merge(raw_stats(channel, bucket_last * SUMMARY_BUCKET, last))
    end

    private def raw_stats(channel : Int32, first : Int32, last : Int32) : RangeStats
      stats = RangeStats::EMPTY
      channels = @block.channels
      data = @block.raw
      (first...last).each { |frame| stats = stats.add(data[frame * channels + channel]) }
      stats
    end

    private def tree_stats(channel : Int32, bucket_first : Int32, bucket_last : Int32) : RangeStats
      channels = @block.channels
      lo = Float32::INFINITY
      hi = -Float32::INFINITY
      squares = 0.0
      left = bucket_first + @size
      right = bucket_last + @size
      while left < right
        if left.odd?
          node = left * channels + channel
          lo = {lo, @min[node]}.min
          hi = {hi, @max[node]}.max
          squares += @squares[node]
          left += 1
        end
        if right.odd?
          right -= 1
          node = right * channels + channel
          lo = {lo, @min[node]}.min
          hi = {hi, @max[node]}.max
          squares += @squares[node]
        end
        left //= 2
        right //= 2
      end
      first = bucket_first * SUMMARY_BUCKET
      last = {bucket_last * SUMMARY_BUCKET, @block.frames}.min
      RangeStats.new(lo, hi, squares, (last - first).to_i64)
    end
  end
end
