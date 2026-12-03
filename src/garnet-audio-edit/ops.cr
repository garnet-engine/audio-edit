module Garnet::AudioEdit
  # What an `EditOp` can reach while it renders: the takes it may insert
  # and the clipboard left by earlier `cut`/`copy` ops in the same list.
  class RenderContext
    property clipboard : SampleBuffer?

    def initialize(@takes : Proc(String, SampleBuffer), @clipboard : SampleBuffer? = nil)
    end

    # The decoded audio of take *name*.
    def take(name : String) : SampleBuffer
      @takes.call(name)
    end
  end

  # One step of a non-destructive edit list: a typed, deterministic
  # transformation of a `SampleBuffer`, written as a JSON object
  # `{"op": "trim", "start": 0, "end": 28000}`.
  #
  # Frame positions refer to the buffer as it is when the op runs (after
  # every earlier op). Ops that take `start`/`end` default to the whole
  # buffer. `OpRegistry#parse` validates the JSON up front; `#apply` checks
  # positions against the actual buffer and raises `Error` with
  # `code: "out_of_range"` and the op's `path` when they do not fit.
  abstract class EditOp
    getter json : Hash(String, JSON::Any)
    getter path : String

    def initialize(params : Params)
      @json = params.json
      @path = params.path
    end

    # The op name, such as `"trim"`.
    abstract def name : String

    abstract def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer

    # The op as JSON, exactly as it was parsed.
    def to_any : JSON::Any
      JSON::Any.new(@json)
    end

    def to_json(json : JSON::Builder) : Nil
      to_any.to_json(json)
    end

    # A stable key for the render cache.
    def cache_key : String
      to_any.to_json
    end

    protected def out_of_range(message : String) : NoReturn
      raise Error.new(message, "out_of_range", @path)
    end

    protected def check_position(value : Int32, buffer : SampleBuffer, field : String) : Int32
      unless 0 <= value <= buffer.frames
        raise Error.new("#{field} #{value} is outside 0..#{buffer.frames}", "out_of_range", "#{@path}/#{field}")
      end
      value
    end
  end

  # The edit ops an edit list may use: their parsers and JSON Schemas.
  #
  # Like `EffectRegistry`, an `OpRegistry` is an object owned by whoever
  # edits (usually an `EditDocument`), never a process-wide table.
  # `.standard` builds a new one with every built-in op, wired to an
  # `EffectRegistry` for the `effects` and `noise_gate` ops; plugins add
  # ops with `#register`.
  class OpRegistry
    getter effects : EffectRegistry
    @parsers = {} of String => Proc(Params, EditOp)
    @descriptions = {} of String => {String, Hash(String, JSON::Any), Array(String)}

    def initialize(@effects : EffectRegistry = EffectRegistry.standard)
    end

    # A new registry with the built-in ops.
    def self.standard(effects : EffectRegistry = EffectRegistry.standard) : OpRegistry
      new(effects).tap { |registry| Ops.register_builtins(registry) }
    end

    # Registers op *name*. *properties* is the JSON Schema of its fields
    # (besides `op`), *required* the fields that must be present.
    def register(name : String, description : String, properties : Hash(String, JSON::Any),
                 required : Array(String) = [] of String, &parser : Params -> EditOp) : Nil
      @parsers[name] = parser
      @descriptions[name] = {description, properties, required}
    end

    def names : Array(String)
      @parsers.keys.sort!
    end

    def op?(name : String) : Bool
      @parsers.has_key?(name)
    end

    # Parses and validates one op object.
    def parse(json : JSON::Any, path : String = "") : EditOp
      params = Params.new(json, path)
      name = params.string("op")
      parser = @parsers[name]? || raise Error.new("Unknown edit op #{name.inspect} (known: #{names.join(", ")})", "invalid_op", params.field("op"))
      _, properties, _ = @descriptions[name]
      params.json.each_key do |key|
        next if key == "op" || properties.has_key?(key)
        raise Error.new("Unknown #{name} field #{key.inspect}", "invalid_value", params.field(key))
      end
      parser.call(params)
    end

    # JSON Schema of one edit op: a `oneOf` over every registered op.
    def schema : JSON::Any
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "oneOf" do
            json.array do
              names.each do |name|
                description, properties, required = @descriptions[name]
                json.object do
                  json.field "type", "object"
                  json.field "description", description
                  json.field "required", ["op"] + required
                  json.field "additionalProperties", false
                  json.field "properties" do
                    json.object do
                      json.field("op") { json.object { json.field "const", name } }
                      properties.each { |key, value| json.field key, value }
                    end
                  end
                end
              end
            end
          end
        end
      end)
    end
  end

  # Base for ops that act on an optional `[start, end)` range.
  abstract class RangeOp < EditOp
    @start : Int32?
    @end : Int32?

    def initialize(params : Params)
      super
      @start = params.int?("start", 0)
      @end = params.int?("end", 0)
      if (s = @start) && (e = @end) && e < s
        raise Error.new("end must be >= start", "invalid_value", params.field("end"))
      end
    end

    # The range resolved against *buffer*, as `{start, count}`.
    def range(buffer : SampleBuffer) : {Int32, Int32}
      first = check_position(@start || 0, buffer, "start")
      last = check_position(@end || buffer.frames, buffer, "end")
      out_of_range("end must be >= start") if last < first
      {first, last - first}
    end

    def self.range_properties : Hash(String, JSON::Any)
      {"start" => JSON.parse(%({"type": "integer", "minimum": 0, "description": "First frame (default 0)"})),
       "end"   => JSON.parse(%({"type": "integer", "minimum": 0, "description": "Frame after the last (default: the end)"}))}
    end
  end

  module Ops
    def self.schema(json : String) : JSON::Any
      JSON.parse(json)
    end

    def self.frame : JSON::Any
      schema(%({"type": "integer", "minimum": 0}))
    end

    def self.length : JSON::Any
      schema(%({"type": "integer", "minimum": 0, "description": "Length in frames"}))
    end

    def self.curve : JSON::Any
      schema(%({"enum": ["linear", "exponential", "logarithmic", "s_curve", "equal_power"]}))
    end

    def self.number : JSON::Any
      schema(%({"type": "number"}))
    end

    def self.string : JSON::Any
      schema(%({"type": "string"}))
    end

    def self.boolean : JSON::Any
      schema(%({"type": "boolean"}))
    end

    def self.quality : JSON::Any
      schema(%({"enum": ["fast", "good", "best"]}))
    end

    def self.props(base : Hash(String, JSON::Any), **extra) : Hash(String, JSON::Any)
      result = base.dup
      extra.each { |key, value| result[key.to_s] = value }
      result
    end

    def self.props(**extra) : Hash(String, JSON::Any)
      props({} of String => JSON::Any, **extra)
    end

    # Inserts (part of) a take, converted to the buffer's rate and channels.
    class InsertTake < EditOp
      getter take : String

      @take : String
      @at : Int32?
      @source_start : Int32
      @length : Int32?
      @gain_db : Float64

      def initialize(params : Params)
        super
        @take = params.string("take")
        @at = params.int?("at", 0)
        @source_start = params.int("source_start", 0, 0)
        @length = params.int?("length", 0)
        @gain_db = params.float("gain_db", 0.0, -96.0, 48.0)
      end

      def name : String
        "insert_take"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        source = context.take(@take)
        source = ChannelMap.convert(source, buffer.channels) if source.channels != buffer.channels
        source = Resampler.convert(source, buffer.sample_rate) if source.sample_rate != buffer.sample_rate
        if @source_start > source.frames
          raise Error.new("source_start #{@source_start} is past the take's #{source.frames} frames", "out_of_range", "#{@path}/source_start")
        end
        length = @length || source.frames - @source_start
        if @source_start.to_i64 + length > source.frames
          raise Error.new("source_start + length exceeds the take's #{source.frames} frames", "out_of_range", "#{@path}/length")
        end
        piece = source.slice(@source_start, length)
        unless @gain_db == 0.0
          gain = AudioEdit.db_to_gain(@gain_db).to_f32
          piece = piece.map { |chunk, _first| chunk.map! { |sample| sample * gain } }
        end
        buffer.insert(check_position(@at || buffer.frames, buffer, "at"), piece)
      end
    end

    class InsertSilence < EditOp
      @at : Int32
      @length : Int32

      def initialize(params : Params)
        super
        @at = params.int("at", nil, 0)
        @length = params.int("length", nil, 0)
      end

      def name : String
        "insert_silence"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        buffer.insert(check_position(@at, buffer, "at"), SampleBuffer.silence(@length, buffer.channels, buffer.sample_rate))
      end
    end

    class Delete < RangeOp
      def name : String
        "delete"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        buffer.delete(start, count)
      end
    end

    # Keeps only `[start, end)` (crop).
    class Trim < RangeOp
      def name : String
        "trim"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        buffer.slice(start, count)
      end
    end

    class Cut < RangeOp
      def name : String
        "cut"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        context.clipboard = buffer.slice(start, count)
        buffer.delete(start, count)
      end
    end

    class Copy < RangeOp
      def name : String
        "copy"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        context.clipboard = buffer.slice(start, count)
        buffer
      end
    end

    # Inserts the clipboard at `at`, or with `"overwrite": true` writes over
    # the frames from `at` (growing the buffer if it runs past the end).
    class Paste < EditOp
      @at : Int32
      @overwrite : Bool

      def initialize(params : Params)
        super
        @at = params.int("at", nil, 0)
        @overwrite = params.bool("overwrite", false)
      end

      def name : String
        "paste"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        clip = context.clipboard || raise Error.new("paste needs an earlier cut or copy", "invalid_op", @path)
        clip = ChannelMap.convert(clip, buffer.channels) if clip.channels != buffer.channels
        clip = Resampler.convert(clip, buffer.sample_rate) if clip.sample_rate != buffer.sample_rate
        at = check_position(@at, buffer, "at")
        if @overwrite
          buffer.replace(at, {clip.frames, buffer.frames - at}.min, clip)
        else
          buffer.insert(at, clip)
        end
      end
    end

    class Silence < RangeOp
      def name : String
        "silence"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        buffer.map(start, count) { |chunk, _first| chunk.fill(0_f32) }
      end
    end

    class Gain < RangeOp
      @db : Float64

      def initialize(params : Params)
        super
        @db = params.float("db", nil, -120.0, 48.0)
      end

      def name : String
        "gain"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        gain = AudioEdit.db_to_gain(@db).to_f32
        buffer.map(start, count) { |chunk, _first| chunk.map! { |sample| sample * gain } }
      end
    end

    class Invert < RangeOp
      def name : String
        "invert"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        buffer.map(start, count) { |chunk, _first| chunk.map! { |sample| -sample } }
      end
    end

    # Scales the range so its sample peak (or true peak with
    # `"true_peak": true`) reaches `peak_db`, or its integrated loudness
    # reaches `lufs`. Silence is left alone.
    class Normalize < RangeOp
      @peak_db : Float64?
      @lufs : Float64?
      @true_peak : Bool

      def initialize(params : Params)
        super
        @peak_db = params.float?("peak_db", -96.0, 0.0)
        @lufs = params.float?("lufs", -70.0, 0.0)
        @true_peak = params.bool("true_peak", false)
        if @peak_db.nil? == @lufs.nil?
          raise Error.new("normalize takes exactly one of peak_db or lufs", "invalid_value", params.path)
        end
      end

      def name : String
        "normalize"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count == 0
        piece = buffer.slice(start, count)
        gain_db = if target = @peak_db
                    peak = @true_peak ? TruePeak.measure(piece) : piece.peak.to_f64
                    return buffer if peak <= 0.0
                    target - AudioEdit.gain_to_db(peak)
                  else
                    measured = Loudness.integrated(piece)
                    return buffer unless measured.finite?
                    (@lufs || measured) - measured
                  end
        gain = AudioEdit.db_to_gain(gain_db).to_f32
        buffer.map(start, count) { |chunk, _first| chunk.map! { |sample| sample * gain } }
      end
    end

    class FadeIn < EditOp
      @start : Int32
      @length : Int32
      @curve : FadeCurve

      def initialize(params : Params)
        super
        @start = params.int("start", 0, 0)
        @length = params.int("length", nil, 0)
        @curve = FadeCurve.from_json_name(params.string("curve", "linear"))
      end

      def name : String
        "fade_in"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start = check_position(@start, buffer, "start")
        check_position(start + @length, buffer, "length")
        return buffer if @length == 0
        channels = buffer.channels
        buffer.map(start, @length) do |chunk, first|
          (chunk.size // channels).times do |frame|
            gain = @curve.gain((first + frame - start + 0.5) / @length).to_f32
            channels.times { |channel| chunk[frame * channels + channel] *= gain }
          end
        end
      end
    end

    class FadeOut < EditOp
      @end : Int32?
      @length : Int32
      @curve : FadeCurve

      def initialize(params : Params)
        super
        @end = params.int?("end", 0)
        @length = params.int("length", nil, 0)
        @curve = FadeCurve.from_json_name(params.string("curve", "linear"))
      end

      def name : String
        "fade_out"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        last = check_position(@end || buffer.frames, buffer, "end")
        out_of_range("fade_out length #{@length} reaches before frame 0") if last - @length < 0
        return buffer if @length == 0
        start = last - @length
        channels = buffer.channels
        buffer.map(start, @length) do |chunk, first|
          (chunk.size // channels).times do |frame|
            gain = @curve.gain(1.0 - (first + frame - start + 0.5) / @length).to_f32
            channels.times { |channel| chunk[frame * channels + channel] *= gain }
          end
        end
      end
    end

    # Removes `[start, end)` and blends across the join over `length`
    # frames centered on it: the audio before the cut keeps playing into
    # the removed part while fading out, and the audio after the cut fades
    # in from slightly before its start. The result is
    # `end - start` frames shorter, like `delete`, but without a click.
    class Crossfade < RangeOp
      @length : Int32
      @curve : FadeCurve

      def initialize(params : Params)
        super
        @length = params.int("length", nil, 0)
        @curve = FadeCurve.from_json_name(params.string("curve", "equal_power"))
        raise Error.new("crossfade needs start and end", "invalid_value", params.path) unless @start && @end
      end

      def name : String
        "crossfade"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        last = start + count
        half = @length // 2
        if start - half < 0 || last + (@length - half) > buffer.frames
          out_of_range("crossfade of #{@length} frames needs #{half} frames before start and #{@length - half} after end")
        end
        return buffer.delete(start, count) if @length == 0
        channels = buffer.channels
        outgoing = buffer.read(start - half, @length)
        incoming = buffer.read(last - half, @length)
        blend = Slice(Float32).new(@length * channels) do |index|
          t = (index // channels + 0.5) / @length
          (outgoing[index].to_f64 * @curve.gain(1.0 - t) + incoming[index].to_f64 * @curve.gain(t)).to_f32
        end
        joined = SampleBuffer.from_interleaved(blend, channels, buffer.sample_rate)
        buffer.replace(start - half, count + @length, joined)
      end
    end

    class Reverse < RangeOp
      def name : String
        "reverse"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count < 2
        channels = buffer.channels
        samples = buffer.read(start, count)
        reversed = Slice(Float32).new(samples.size) do |index|
          frame = index // channels
          samples[(count - 1 - frame) * channels + index % channels]
        end
        buffer.replace(start, count, SampleBuffer.from_interleaved(reversed, channels, buffer.sample_rate))
      end
    end

    # Converts the whole buffer to another sample rate (same pitch and duration).
    class Resample < EditOp
      @rate : Int32
      @quality : Resampler::Quality

      def initialize(params : Params)
        super
        @rate = params.int("rate", nil, 1_000, 768_000)
        @quality = Resampler::Quality.from_json_name(params.string("quality", "good"))
      end

      def name : String
        "resample"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        Resampler.convert(buffer, @rate, @quality)
      end
    end

    # Plays the range faster or slower like tape: `semitones` up shortens it.
    class Varispeed < RangeOp
      @semitones : Float64
      @quality : Resampler::Quality

      def initialize(params : Params)
        super
        @semitones = params.float("semitones", nil, -48.0, 48.0)
        @quality = Resampler::Quality.from_json_name(params.string("quality", "good"))
      end

      def name : String
        "varispeed"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count == 0 || @semitones == 0.0
        ratio = 2.0 ** (-@semitones / 12.0)
        output = Resampler.new(ratio, @quality).process(buffer.read(start, count), buffer.channels)
        buffer.replace(start, count, SampleBuffer.from_interleaved(output, buffer.channels, buffer.sample_rate))
      end
    end

    class ConvertChannels < EditOp
      @matrix : Array(Array(Float64))?
      @channels : Int32

      def initialize(params : Params)
        super
        @channels = params.int("channels", nil, 1, MAX_CHANNELS)
        @matrix = params.has?("matrix") ? params.array("matrix").map_with_index do |row, index|
          (row.as_a? || raise Error.new("matrix rows must be arrays", "invalid_value", "#{params.field("matrix")}/#{index}")).map do |gain|
            gain.as_f? || gain.as_i64?.try(&.to_f64) || raise Error.new("matrix gains must be numbers", "invalid_value", "#{params.field("matrix")}/#{index}")
          end
        end : nil
      end

      def name : String
        "convert_channels"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        ChannelMap.convert(buffer, @channels, @matrix)
      rescue ex : Error
        raise Error.new(ex.message.to_s, ex.code, @path)
      end
    end

    # Changes the range's duration by `ratio` without changing pitch (WSOLA).
    class TimeStretch < RangeOp
      @ratio : Float64

      def initialize(params : Params)
        super
        @ratio = params.float("ratio", nil, Wsola::MIN_RATIO, Wsola::MAX_RATIO)
      end

      def name : String
        "time_stretch"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count == 0 || @ratio == 1.0
        output = Wsola.stretch(buffer.read(start, count), buffer.channels, buffer.sample_rate, @ratio)
        buffer.replace(start, count, SampleBuffer.from_interleaved(output, buffer.channels, buffer.sample_rate))
      end
    end

    # Shifts pitch by `semitones` keeping duration: WSOLA stretch by the
    # pitch ratio, then band-limited resampling back to the original length.
    class PitchShift < RangeOp
      @semitones : Float64
      @quality : Resampler::Quality

      def initialize(params : Params)
        super
        @semitones = params.float("semitones", nil, -24.0, 24.0)
        @quality = Resampler::Quality.from_json_name(params.string("quality", "good"))
      end

      def name : String
        "pitch_shift"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count == 0 || @semitones == 0.0
        ratio = 2.0 ** (@semitones / 12.0)
        stretched = Wsola.stretch(buffer.read(start, count), buffer.channels, buffer.sample_rate, ratio)
        output = Resampler.new(1.0 / ratio, @quality).process(stretched, buffer.channels, count)
        buffer.replace(start, count, SampleBuffer.from_interleaved(output, buffer.channels, buffer.sample_rate))
      end
    end

    # Runs an effect chain (see `EffectRegistry`) over the range.
    class Effects < RangeOp
      @chain : JSON::Any
      @tail : Bool

      def initialize(params : Params, @effects : EffectRegistry)
        super(params)
        @chain = params.json["chain"]? || raise Error.new("Missing array \"chain\"", "invalid_value", params.field("chain"))
        @effects.chain(@chain, params.field("chain")) # validate now
        @tail = params.bool("tail", false)
      end

      def name : String
        "effects"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        @effects.chain(@chain, "#{@path}/chain").render(buffer, start, count, @tail)
      end
    end

    # Subtracts each channel's mean over the range.
    class DcRemove < RangeOp
      def name : String
        "dc_remove"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        return buffer if count == 0
        channels = buffer.channels
        sums = Array.new(channels, 0.0)
        buffer.each_chunk(start, count) do |chunk, _first|
          chunk.each_with_index { |sample, index| sums[index % channels] += sample }
        end
        offsets = sums.map { |sum| (sum / count).to_f32 }
        buffer.map(start, count) do |chunk, _first|
          chunk.size.times { |index| chunk[index] -= offsets[index % channels] }
        end
      end
    end

    class NoiseGate < RangeOp
      @effect_json : Hash(String, JSON::Any)

      def initialize(params : Params, @effects : EffectRegistry)
        super(params)
        @effect_json = {"type" => JSON::Any.new("noise_gate")} of String => JSON::Any
        {"threshold_db", "attack_ms", "hold_ms", "release_ms", "floor_db"}.each do |key|
          @effect_json[key] = params.json[key] if params.has?(key)
        end
        @effects.create(JSON::Any.new(@effect_json), params.path)
      end

      def name : String
        "noise_gate"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        start, count = range(buffer)
        EffectChain.new([@effects.create(JSON::Any.new(@effect_json), @path)]).render(buffer, start, count)
      end
    end

    # Trims leading and trailing audio quieter than `threshold_db`,
    # keeping `pad_ms` of it on each side.
    class TrimSilence < EditOp
      @threshold_db : Float64
      @pad_ms : Float64

      def initialize(params : Params)
        super
        @threshold_db = params.float("threshold_db", -50.0, -120.0, 0.0)
        @pad_ms = params.float("pad_ms", 0.0, 0.0, 10_000.0)
      end

      def name : String
        "trim_silence"
      end

      def apply(buffer : SampleBuffer, context : RenderContext) : SampleBuffer
        range = Analysis.audible_range(buffer, @threshold_db, @pad_ms * 0.001)
        buffer.slice(range.start, range.length)
      end
    end

    def self.register_builtins(registry : OpRegistry) : Nil
      range = RangeOp.range_properties
      registry.register("insert_take", "Insert (part of) a take, converted to the buffer's rate and channels",
        props(take: string, at: frame, source_start: frame, length: length, gain_db: number), ["take"]) { |params| InsertTake.new(params).as(EditOp) }
      registry.register("insert_silence", "Insert silence", props(at: frame, length: length), ["at", "length"]) { |params| InsertSilence.new(params).as(EditOp) }
      registry.register("delete", "Remove a range", range) { |params| Delete.new(params).as(EditOp) }
      registry.register("trim", "Keep only a range (crop)", range) { |params| Trim.new(params).as(EditOp) }
      registry.register("cut", "Remove a range into the clipboard", range) { |params| Cut.new(params).as(EditOp) }
      registry.register("copy", "Copy a range into the clipboard", range) { |params| Copy.new(params).as(EditOp) }
      registry.register("paste", "Insert (or overwrite with) the clipboard", props(at: frame, overwrite: boolean), ["at"]) { |params| Paste.new(params).as(EditOp) }
      registry.register("silence", "Zero a range", range) { |params| Silence.new(params).as(EditOp) }
      registry.register("gain", "Change level by db", props(range, db: number), ["db"]) { |params| Gain.new(params).as(EditOp) }
      registry.register("invert", "Flip polarity", range) { |params| Invert.new(params).as(EditOp) }
      registry.register("normalize", "Scale to a peak (dBFS / dBTP) or integrated loudness (LUFS)",
        props(range, peak_db: number, lufs: number, true_peak: boolean)) { |params| Normalize.new(params).as(EditOp) }
      registry.register("fade_in", "Fade in over length frames from start", props(start: frame, length: length, curve: curve), ["length"]) { |params| FadeIn.new(params).as(EditOp) }
      registry.register("fade_out", "Fade out over length frames ending at end", props(end: frame, length: length, curve: curve), ["length"]) { |params| FadeOut.new(params).as(EditOp) }
      registry.register("crossfade", "Remove a range, crossfading across the join", props(range, length: length, curve: curve), ["start", "end", "length"]) { |params| Crossfade.new(params).as(EditOp) }
      registry.register("reverse", "Reverse a range", range) { |params| Reverse.new(params).as(EditOp) }
      registry.register("resample", "Convert the sample rate (windowed sinc)",
        props(rate: JSON.parse(%({"type": "integer", "minimum": 1000, "maximum": 768000})), quality: quality), ["rate"]) { |params| Resample.new(params).as(EditOp) }
      registry.register("varispeed", "Tape-style speed change (pitch and duration together)",
        props(range, semitones: number, quality: quality), ["semitones"]) { |params| Varispeed.new(params).as(EditOp) }
      registry.register("convert_channels", "Change the channel count (default or explicit matrix)",
        props(channels: JSON.parse(%({"type": "integer", "minimum": 1, "maximum": 32})), matrix: JSON.parse(%({"type": "array", "items": {"type": "array", "items": {"type": "number"}}}))), ["channels"]) { |params| ConvertChannels.new(params).as(EditOp) }
      registry.register("time_stretch", "Change duration keeping pitch (WSOLA)", props(range, ratio: number), ["ratio"]) { |params| TimeStretch.new(params).as(EditOp) }
      registry.register("pitch_shift", "Change pitch keeping duration (WSOLA + resampling)",
        props(range, semitones: number, quality: quality), ["semitones"]) { |params| PitchShift.new(params).as(EditOp) }
      registry.register("effects", "Run an offline effect chain",
        props(range, chain: JSON.parse(%({"type": "array", "items": {"type": "object"}})), tail: boolean), ["chain"]) { |params| Effects.new(params, registry.effects).as(EditOp) }
      registry.register("dc_remove", "Remove DC offset (per-channel mean)", range) { |params| DcRemove.new(params).as(EditOp) }
      registry.register("noise_gate", "Gate audio below a threshold",
        props(range, threshold_db: number, attack_ms: number, hold_ms: number, release_ms: number, floor_db: number)) { |params| NoiseGate.new(params, registry.effects).as(EditOp) }
      registry.register("trim_silence", "Trim quiet audio from both ends", props(threshold_db: number, pad_ms: number)) { |params| TrimSilence.new(params).as(EditOp) }
    end
  end
end
