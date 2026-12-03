module Garnet::AudioEdit
  # Renders edit lists, caching decoded takes and the buffer after every
  # op prefix.
  #
  # Buffers share blocks, so caching each prefix costs only the blocks each
  # op created. Appending an op re-runs just that op; changing op `i`
  # re-runs from `i`; undoing an append is a cache hit. Renders are
  # deterministic: the same edit list and takes give a buffer with the same
  # `SampleBuffer#checksum`.
  class Renderer
    # Decodes a take file. The default resolves relative paths against
    # *base_dir* and loads them with `AudioFile.load`.
    alias Loader = Proc(String, SampleBuffer)

    record Step, key : String, buffer : SampleBuffer, clipboard : SampleBuffer?

    getter base_dir : String
    @loader : Loader
    @takes = {} of String => SampleBuffer
    @steps = [] of Step
    @base_key = ""

    def initialize(@base_dir : String = Dir.current, loader : Loader? = nil)
      dir = @base_dir
      @loader = loader || ->(file : String) { AudioFile.load(Path[file].expand(dir)) }
    end

    # Forgets decoded take *file* (for example after an external editor
    # saved it), so the next render reloads it.
    def invalidate_take(file : String) : Nil
      @takes.delete(file)
      @base_key = ""
      @steps.clear
    end

    def clear : Nil
      @takes.clear
      @steps.clear
      @base_key = ""
    end

    # Renders *edits* starting from an empty buffer with *channels* and
    # *sample_rate*. *takes* maps take names to files.
    def render(sample_rate : Int32, channels : Int32, takes : Hash(String, String), edits : Array(EditOp)) : SampleBuffer
      prefix(sample_rate, channels, takes, edits, edits.size)
    end

    # The buffer after the first *count* edits.
    def prefix(sample_rate : Int32, channels : Int32, takes : Hash(String, String), edits : Array(EditOp), count : Int32) : SampleBuffer
      base_key = "#{sample_rate}:#{channels}:#{takes.to_a.sort.to_json}"
      unless base_key == @base_key
        @base_key = base_key
        @steps.clear
      end
      reuse = 0
      while reuse < {count, @steps.size}.min && @steps[reuse].key == edits[reuse].cache_key
        reuse += 1
      end
      @steps.truncate(0, reuse) if @steps.size > reuse && reuse < count
      buffer = reuse == 0 ? SampleBuffer.new(channels, sample_rate) : @steps[reuse - 1].buffer
      clipboard = reuse == 0 ? nil : @steps[reuse - 1].clipboard
      context = RenderContext.new(->(name : String) { take(takes, name) }, clipboard)
      (reuse...count).each do |index|
        op = edits[index]
        buffer = op.apply(buffer, context)
        @steps.truncate(0, index) if @steps.size > index
        @steps << Step.new(op.cache_key, buffer, context.clipboard)
      end
      buffer
    end

    private def take(takes : Hash(String, String), name : String) : SampleBuffer
      file = takes[name]? || raise Error.new("Unknown take #{name.inspect}", "unknown_take")
      @takes[file] ||= @loader.call(file)
    end
  end
end
