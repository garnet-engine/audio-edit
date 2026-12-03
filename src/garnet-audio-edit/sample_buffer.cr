module Garnet::AudioEdit
  # An immutable, block-based sequence of interleaved Float32 frames at a
  # fixed sample rate and channel count (mono, stereo or more).
  #
  # Every edit returns a new buffer that shares untouched `Block`s with the
  # original, so keeping the previous buffer is a cheap, exact undo:
  #
  # ```
  # take = AudioEdit::SampleBuffer.from_interleaved(samples, channels: 2, sample_rate: 48_000)
  # cut = take.delete(1_000, 4_800) # shares every block outside the cut
  # louder = cut.map(0, cut.frames) { |chunk, _first| chunk.map! { |sample| sample * 2 } }
  # ```
  #
  # Frame positions are `Int32`, which covers about 12 hours at 48 kHz.
  class SampleBuffer
    getter channels : Int32
    getter sample_rate : Int32
    getter frames : Int32
    getter blocks : Array(Block)
    @starts : Array(Int32)

    def initialize(@channels : Int32, @sample_rate : Int32, blocks : Array(Block) = [] of Block)
      AudioEdit.check_format(@channels, @sample_rate)
      @blocks = [] of Block
      blocks.each do |block|
        raise ArgumentError.new("Block has #{block.channels} channels, buffer has #{@channels}") unless block.channels == @channels
        @blocks << block unless block.frames == 0
      end
      @starts = Array(Int32).new(@blocks.size)
      total = 0_i64
      @blocks.each do |block|
        @starts << total.to_i32
        total += block.frames
      end
      raise ArgumentError.new("SampleBuffer exceeds #{Int32::MAX} frames") if total > Int32::MAX
      @frames = total.to_i32
    end

    # Copies interleaved *data* into `BLOCK_FRAMES`-frame blocks.
    def self.from_interleaved(data : Slice(Float32), channels : Int32, sample_rate : Int32) : SampleBuffer
      AudioEdit.check_format(channels, sample_rate)
      raise ArgumentError.new("Sample data must hold whole frames") unless data.size % channels == 0
      blocks = [] of Block
      step = BLOCK_FRAMES * channels
      offset = 0
      while offset < data.size
        count = {step, data.size - offset}.min
        blocks << Block.copy(data[offset, count], channels)
        offset += count
      end
      new(channels, sample_rate, blocks)
    end

    # Builds a buffer from per-channel (planar) arrays of equal length.
    def self.from_channels(channel_data : Array(Array(Float32)), sample_rate : Int32) : SampleBuffer
      raise ArgumentError.new("At least one channel is required") if channel_data.empty?
      frames = channel_data.first.size
      raise ArgumentError.new("Channels differ in length") unless channel_data.all? { |data| data.size == frames }
      channels = channel_data.size
      interleaved = Slice(Float32).new(frames * channels) { |index| channel_data[index % channels][index // channels] }
      from_interleaved(interleaved, channels, sample_rate)
    end

    # *frames* zeroed frames.
    def self.silence(frames : Int32, channels : Int32, sample_rate : Int32) : SampleBuffer
      raise ArgumentError.new("Silence length must be >= 0") if frames < 0
      blocks = [] of Block
      remaining = frames
      while remaining > 0
        count = {remaining, BLOCK_FRAMES}.min
        blocks << Block.silence(count, channels)
        remaining -= count
      end
      new(channels, sample_rate, blocks)
    end

    def empty? : Bool
      @frames == 0
    end

    # Length in seconds.
    def duration : Float64
      @frames / @sample_rate
    end

    def sample(frame : Int32, channel : Int32) : Float32
      check_range(frame, 1)
      raise IndexError.new("Channel #{channel} out of range") unless 0 <= channel < @channels
      index = block_index(frame)
      @blocks[index][frame - @starts[index], channel]
    end

    # Copies frames `[start, start + count)` into a new interleaved slice.
    def read(start : Int32 = 0, count : Int32 = @frames - start) : Slice(Float32)
      check_range(start, count)
      output = Slice(Float32).new(count * @channels)
      each_chunk(start, count) do |chunk, first|
        chunk.copy_to(output[(first - start) * @channels, chunk.size])
      end
      output
    end

    # Copies one channel of frames `[start, start + count)`.
    def read_channel(channel : Int32, start : Int32 = 0, count : Int32 = @frames - start) : Slice(Float32)
      raise IndexError.new("Channel #{channel} out of range") unless 0 <= channel < @channels
      check_range(start, count)
      output = Slice(Float32).new(count)
      each_chunk(start, count) do |chunk, first|
        base = first - start
        (chunk.size // @channels).times { |frame| output[base + frame] = chunk[frame * @channels + channel] }
      end
      output
    end

    # Averages every channel of frames `[start, start + count)` into one.
    def read_mono(start : Int32 = 0, count : Int32 = @frames - start) : Slice(Float32)
      check_range(start, count)
      output = Slice(Float32).new(count)
      scale = 1_f32 / @channels
      each_chunk(start, count) do |chunk, first|
        base = first - start
        (chunk.size // @channels).times do |frame|
          sum = 0_f32
          @channels.times { |channel| sum += chunk[frame * @channels + channel] }
          output[base + frame] = sum * scale
        end
      end
      output
    end

    # Yields read-only views of the stored samples covering frames
    # `[start, start + count)`, with each view's first absolute frame.
    def each_chunk(start : Int32 = 0, count : Int32 = @frames - start, & : Slice(Float32), Int32 ->) : Nil
      check_range(start, count)
      return if count == 0
      last = start + count
      index = block_index(start)
      while index < @blocks.size && @starts[index] < last
        block = @blocks[index]
        first = {start, @starts[index]}.max
        stop = {last, @starts[index] + block.frames}.min
        local = first - @starts[index]
        yield block.samples[local * @channels, (stop - first) * @channels], first
        index += 1
      end
    end

    # Yields each block overlapping frames `[start, start + count)` with
    # its first absolute frame.
    def each_block(start : Int32 = 0, count : Int32 = @frames - start, & : Block, Int32 ->) : Nil
      check_range(start, count)
      return if count == 0
      index = block_index(start)
      while index < @blocks.size && @starts[index] < start + count
        yield @blocks[index], @starts[index]
        index += 1
      end
    end

    # Frames `[start, start + count)` as a buffer sharing whole blocks.
    def slice(start : Int32, count : Int32) : SampleBuffer
      check_range(start, count)
      SampleBuffer.new(@channels, @sample_rate, block_range(start, count))
    end

    # Removes frames `[start, start + count)`.
    def delete(start : Int32, count : Int32) : SampleBuffer
      check_range(start, count)
      return self if count == 0
      join(block_range(0, start), block_range(start + count, @frames - start - count))
    end

    # Inserts *other* before frame *at*.
    def insert(at : Int32, other : SampleBuffer) : SampleBuffer
      check_range(at, 0)
      check_compatible(other)
      return self if other.empty?
      join(block_range(0, at), other.blocks, block_range(at, @frames - at))
    end

    # Replaces frames `[start, start + count)` with *other*, whose length may differ.
    def replace(start : Int32, count : Int32, other : SampleBuffer) : SampleBuffer
      check_range(start, count)
      check_compatible(other)
      join(block_range(0, start), other.blocks, block_range(start + count, @frames - start - count))
    end

    # Appends *other*.
    def concat(other : SampleBuffer) : SampleBuffer
      insert(@frames, other)
    end

    # Copies only the blocks overlapping frames `[start, start + count)`
    # and yields each copy's overlapping samples (writable) with the
    # absolute frame of their first sample. Blocks outside the range stay
    # shared.
    def map(start : Int32 = 0, count : Int32 = @frames - start, & : Slice(Float32), Int32 ->) : SampleBuffer
      check_range(start, count)
      return self if count == 0
      last = start + count
      blocks = @blocks.dup
      index = block_index(start)
      while index < @blocks.size && @starts[index] < last
        block = @blocks[index]
        data = block.raw.dup
        first = {start, @starts[index]}.max
        stop = {last, @starts[index] + block.frames}.min
        local = first - @starts[index]
        yield data[local * @channels, (stop - first) * @channels], first
        blocks[index] = Block.adopt(data, @channels)
        index += 1
      end
      SampleBuffer.new(@channels, @sample_rate, blocks)
    end

    # The same samples relabelled with *rate* (no conversion).
    def with_sample_rate(rate : Int32) : SampleBuffer
      SampleBuffer.new(@channels, rate, @blocks)
    end

    # Rebuilds the buffer from full `BLOCK_FRAMES` blocks, undoing the
    # fragmentation many small edits leave behind.
    def compact : SampleBuffer
      SampleBuffer.from_interleaved(read, @channels, @sample_rate)
    end

    # Reports whether both buffers hold the same format and bit-identical samples.
    def same_samples?(other : SampleBuffer) : Bool
      return false unless other.channels == @channels && other.sample_rate == @sample_rate && other.frames == @frames
      a = read
      b = other.read
      a.size.times { |index| return false unless a[index].unsafe_as(UInt32) == b[index].unsafe_as(UInt32) }
      true
    end

    # FNV-1a 64-bit hash over the format and every sample's bit pattern.
    # Equal checksums mean a deterministic render reproduced exactly.
    def checksum : UInt64
      hash = 0xcbf29ce484222325_u64
      mix = ->(value : UInt32) do
        4.times do |shift|
          hash ^= (value >> (shift * 8)) & 0xff
          hash &*= 0x100000001b3_u64
        end
      end
      mix.call(@channels.to_u32)
      mix.call(@sample_rate.to_u32)
      each_chunk do |chunk, _first|
        chunk.each { |sample| mix.call(sample.unsafe_as(UInt32)) }
      end
      hash
    end

    # Largest absolute sample over frames `[start, start + count)`, from block summaries.
    def peak(start : Int32 = 0, count : Int32 = @frames - start) : Float32
      peak = 0_f32
      @channels.times { |channel| peak = {peak, stats(channel, start, count).peak}.max }
      peak
    end

    # Exact min/max/RMS stats on *channel* over frames `[start, start + count)`.
    def stats(channel : Int32, start : Int32 = 0, count : Int32 = @frames - start) : RangeStats
      check_range(start, count)
      stats = RangeStats::EMPTY
      last = start + count
      each_block(start, count) do |block, block_start|
        first = {start, block_start}.max - block_start
        stop = {last, block_start + block.frames}.min - block_start
        stats = stats.merge(block.summary.query(channel, first, stop))
      end
      stats
    end

    protected def block_start(index : Int32) : Int32
      @starts[index]
    end

    protected def block_index(frame : Int32) : Int32
      return @blocks.size if frame >= @frames
      index = @starts.bsearch_index { |start| start > frame } || @starts.size
      index - 1
    end

    private def block_range(start : Int32, count : Int32) : Array(Block)
      result = [] of Block
      return result if count == 0
      last = start + count
      index = block_index(start)
      while index < @blocks.size && @starts[index] < last
        block = @blocks[index]
        first = {start, @starts[index]}.max
        stop = {last, @starts[index] + block.frames}.min
        result << block.slice(first - @starts[index], stop - first)
        index += 1
      end
      result
    end

    # Concatenates block lists, merging a short pair at each seam into one
    # block so repeated edits do not fragment the buffer.
    private def join(*lists : Array(Block)) : SampleBuffer
      result = [] of Block
      lists.each do |list|
        list.each do |block|
          if (last = result.last?) && last.frames + block.frames <= BLOCK_FRAMES &&
             (last.frames < BLOCK_FRAMES // 2 || block.frames < BLOCK_FRAMES // 2)
            merged = Slice(Float32).new((last.frames + block.frames) * @channels)
            last.raw.copy_to(merged)
            block.raw.copy_to(merged[last.raw.size, block.raw.size])
            result[-1] = Block.adopt(merged, @channels)
          else
            result << block
          end
        end
      end
      SampleBuffer.new(@channels, @sample_rate, result)
    end

    private def check_range(start : Int32, count : Int32) : Nil
      unless start >= 0 && count >= 0 && start.to_i64 + count <= @frames
        raise IndexError.new("Frame range #{start}+#{count} is outside 0...#{@frames}")
      end
    end

    private def check_compatible(other : SampleBuffer) : Nil
      unless other.channels == @channels && other.sample_rate == @sample_rate
        raise ArgumentError.new("Buffers differ in format (#{other.channels} ch @ #{other.sample_rate} Hz vs #{@channels} ch @ #{@sample_rate} Hz)")
      end
    end
  end
end
