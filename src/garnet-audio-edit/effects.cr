module Garnet::AudioEdit
  # Reads typed, range-checked fields from an operation's or effect's JSON
  # object, raising `Error` with the field's path on bad input.
  struct Params
    getter json : Hash(String, JSON::Any)
    getter path : String

    def initialize(json : JSON::Any, @path : String = "")
      @json = json.as_h? || raise Error.new("Expected a JSON object", "invalid_value", @path)
    end

    def initialize(@json : Hash(String, JSON::Any), @path : String = "")
    end

    def has?(key : String) : Bool
      @json.has_key?(key) && !@json[key].raw.nil?
    end

    def float(key : String, default : Float64? = nil, min : Float64 = -Float64::MAX, max : Float64 = Float64::MAX) : Float64
      value = @json[key]?
      if value.nil? || value.raw.nil?
        return default || raise Error.new("Missing number #{key.inspect}", "invalid_value", field(key))
      end
      number = value.as_f? || value.as_i64?.try(&.to_f64) || raise Error.new("#{key} must be a number", "invalid_value", field(key))
      unless number.finite? && min <= number <= max
        raise Error.new("#{key} must be within #{min} and #{max}, got #{number}", "out_of_range", field(key))
      end
      number
    end

    def float?(key : String, min : Float64 = -Float64::MAX, max : Float64 = Float64::MAX) : Float64?
      has?(key) ? float(key, nil, min, max) : nil
    end

    def int(key : String, default : Int32? = nil, min : Int32 = Int32::MIN, max : Int32 = Int32::MAX) : Int32
      value = @json[key]?
      if value.nil? || value.raw.nil?
        return default || raise Error.new("Missing integer #{key.inspect}", "invalid_value", field(key))
      end
      number = value.as_i64? || raise Error.new("#{key} must be an integer", "invalid_value", field(key))
      unless min <= number <= max
        raise Error.new("#{key} must be within #{min} and #{max}, got #{number}", "out_of_range", field(key))
      end
      number.to_i32
    end

    def int?(key : String, min : Int32 = Int32::MIN, max : Int32 = Int32::MAX) : Int32?
      has?(key) ? int(key, nil, min, max) : nil
    end

    def string(key : String, default : String? = nil) : String
      value = @json[key]?
      if value.nil? || value.raw.nil?
        return default || raise Error.new("Missing string #{key.inspect}", "invalid_value", field(key))
      end
      value.as_s? || raise Error.new("#{key} must be a string", "invalid_value", field(key))
    end

    def string?(key : String) : String?
      has?(key) ? string(key) : nil
    end

    def bool(key : String, default : Bool) : Bool
      value = @json[key]?
      return default if value.nil? || value.raw.nil?
      flag = value.as_bool?
      raise Error.new("#{key} must be true or false", "invalid_value", field(key)) if flag.nil?
      flag
    end

    def array(key : String) : Array(JSON::Any)
      value = @json[key]? || raise Error.new("Missing array #{key.inspect}", "invalid_value", field(key))
      value.as_a? || raise Error.new("#{key} must be an array", "invalid_value", field(key))
    end

    def field(key : String) : String
      "#{@path}/#{key}"
    end

    def nested(key : String) : Params
      Params.new(@json[key]? || raise(Error.new("Missing object #{key.inspect}", "invalid_value", field(key))), field(key))
    end
  end

  # One DSP effect that processes interleaved Float32 audio with any channel
  # count, offline (`EffectChain`) or on a live mixer bus (`LiveEffect`).
  #
  # This is the proposed `AudioEffect` plugin kind from the editor-modes
  # plan: an effect is a JSON object `{"type": "highpass", "cutoff_hz": 80}`
  # whose fields are its parameters, created through `EffectRegistry` and
  # described by a JSON Schema there. Processing is streaming and
  # deterministic: the same parameters, input and call boundaries always give
  # the same output, so offline renders checksum the same every time.
  abstract class AudioEffect
    # The registry type name, such as `"highpass"`.
    abstract def type : String

    # Current parameters as JSON fields (without `type`).
    abstract def params : Hash(String, JSON::Any)

    # Processes interleaved *buffer* (`frames * channels` samples) in place.
    # Successive calls continue the same stream; call `#reset` between
    # unrelated streams.
    abstract def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil

    # Clears filter and delay state.
    def reset : Nil
    end

    # How long the effect keeps sounding after its input stops (reverb and
    # delay tails), for offline renders that should not cut it off.
    def tail_seconds : Float64
      0.0
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "type", type
        params.each { |key, value| json.field key, value }
      end
    end

    def to_any : JSON::Any
      JSON.parse(to_json)
    end
  end

  # Runs one stereo `Audio::Effect` per channel pair, so the `audio` shard's
  # live DSP (biquads, compressor, delay, reverb) works on mono and
  # multichannel buffers. A lone last channel is fed to both sides and
  # their average written back.
  class StereoDspEffect < AudioEffect
    getter type : String
    getter params : Hash(String, JSON::Any)
    getter tail_seconds : Float64
    @factory : Proc(Audio::Effect)
    @instances = [] of Audio::Effect
    @scratch = Slice(Float32).empty

    def initialize(@type : String, @params : Hash(String, JSON::Any), @tail_seconds : Float64 = 0.0, &@factory : -> Audio::Effect)
    end

    def reset : Nil
      @instances.each(&.reset)
    end

    def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      pairs = (channels + 1) // 2
      while @instances.size < pairs
        @instances << @factory.call
      end
      frames = buffer.size // channels
      @scratch = Slice(Float32).new(frames * 2) if @scratch.size < frames * 2
      scratch = @scratch[0, frames * 2]
      pairs.times do |pair|
        left = pair * 2
        right = left + 1 < channels ? left + 1 : left
        frames.times do |frame|
          scratch[frame * 2] = buffer[frame * channels + left]
          scratch[frame * 2 + 1] = buffer[frame * channels + right]
        end
        @instances[pair].process(scratch, sample_rate)
        frames.times do |frame|
          if right == left
            buffer[frame * channels + left] = (scratch[frame * 2] + scratch[frame * 2 + 1]) * 0.5_f32
          else
            buffer[frame * channels + left] = scratch[frame * 2]
            buffer[frame * channels + right] = scratch[frame * 2 + 1]
          end
        end
      end
    end
  end

  # Constant gain in decibels.
  class GainEffect < AudioEffect
    getter db : Float64

    def initialize(@db : Float64)
    end

    def type : String
      "gain"
    end

    def params : Hash(String, JSON::Any)
      {"db" => JSON::Any.new(@db)}
    end

    def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      gain = AudioEdit.db_to_gain(@db).to_f32
      buffer.map! { |sample| sample * gain }
    end
  end

  # One-pole DC-blocking high-pass, `y = x - x₁ + R·y₁`, per channel.
  class DcBlockerEffect < AudioEffect
    getter cutoff_hz : Float64
    @x1 = [] of Float64
    @y1 = [] of Float64

    def initialize(@cutoff_hz : Float64 = 10.0)
    end

    def type : String
      "dc_blocker"
    end

    def params : Hash(String, JSON::Any)
      {"cutoff_hz" => JSON::Any.new(@cutoff_hz)}
    end

    def reset : Nil
      @x1.fill(0.0)
      @y1.fill(0.0)
    end

    def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      while @x1.size < channels
        @x1 << 0.0
        @y1 << 0.0
      end
      r = ::Math.exp(-2.0 * ::Math::PI * @cutoff_hz / sample_rate)
      (buffer.size // channels).times do |frame|
        channels.times do |channel|
          index = frame * channels + channel
          x = buffer[index].to_f64
          y = x - @x1[channel] + r * @y1[channel]
          @x1[channel] = x
          @y1[channel] = y
          buffer[index] = y.to_f32
        end
      end
    end
  end

  # Downward noise gate with hold. The detector follows the loudest channel
  # with instant attack and a 10 ms release; once it falls below
  # *threshold_db* for longer than *hold_ms*, the gain glides to
  # *floor_db* over *release_ms*, and returns to unity over *attack_ms*
  # when the signal comes back. All channels share one gain.
  class NoiseGateEffect < AudioEffect
    getter threshold_db : Float64
    getter attack_ms : Float64
    getter hold_ms : Float64
    getter release_ms : Float64
    getter floor_db : Float64
    @envelope = 0.0
    @gain = 1.0
    @held = 0

    def initialize(@threshold_db : Float64 = -50.0, @attack_ms : Float64 = 1.0, @hold_ms : Float64 = 20.0,
                   @release_ms : Float64 = 80.0, @floor_db : Float64 = -80.0)
    end

    def type : String
      "noise_gate"
    end

    def params : Hash(String, JSON::Any)
      {"threshold_db" => JSON::Any.new(@threshold_db), "attack_ms" => JSON::Any.new(@attack_ms),
       "hold_ms" => JSON::Any.new(@hold_ms), "release_ms" => JSON::Any.new(@release_ms),
       "floor_db" => JSON::Any.new(@floor_db)}
    end

    def reset : Nil
      @envelope = 0.0
      @gain = 1.0
      @held = 0
    end

    def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      threshold = AudioEdit.db_to_gain(@threshold_db)
      floor = AudioEdit.db_to_gain(@floor_db)
      detector_release = ::Math.exp(-1.0 / (sample_rate * 0.010))
      attack_step = (1.0 - floor) / {sample_rate * @attack_ms * 0.001, 1.0}.max
      release_step = (1.0 - floor) / {sample_rate * @release_ms * 0.001, 1.0}.max
      hold_frames = (sample_rate * @hold_ms * 0.001).round.to_i
      (buffer.size // channels).times do |frame|
        level = 0.0
        channels.times { |channel| level = {level, buffer[frame * channels + channel].abs.to_f64}.max }
        @envelope = level > @envelope ? level : @envelope * detector_release + level * (1.0 - detector_release)
        if @envelope >= threshold
          @held = hold_frames
          @gain = {@gain + attack_step, 1.0}.min
        elsif @held > 0
          @held -= 1
        else
          @gain = {@gain - release_step, floor}.max
        end
        gain = @gain.to_f32
        channels.times { |channel| buffer[frame * channels + channel] *= gain }
      end
    end
  end

  # Creates `AudioEffect`s from JSON and describes their parameters.
  #
  # ```
  # effects = AudioEdit::EffectRegistry.standard
  # chain = effects.chain(JSON.parse(%([{"type": "highpass", "cutoff_hz": 80},
  #                                     {"type": "limiter", "ceiling_db": -1}])))
  # ```
  #
  # A registry is an ordinary object: whoever owns the editing session
  # (a document, a mode, a World resource) creates one and passes it on;
  # there is no process-wide registry. `.standard` returns a new registry
  # holding the built-in effects, and plugins add theirs with `#register`,
  # giving a parameter schema (the JSON Schema `properties` of the effect
  # object) and a factory.
  class EffectRegistry
    record Entry, type : String, description : String, properties : Hash(String, JSON::Any),
      factory : Proc(Params, AudioEffect)

    @entries = {} of String => Entry

    # A new registry with the built-in effects.
    def self.standard : EffectRegistry
      new.tap(&.register_builtins)
    end

    def register(type : String, description : String, properties : Hash(String, JSON::Any), &factory : Params -> AudioEffect) : Nil
      @entries[type] = Entry.new(type, description, properties, factory)
    end

    def types : Array(String)
      @entries.keys.sort!
    end

    def entry?(type : String) : Entry?
      @entries[type]?
    end

    # Builds the effect described by *json* (`{"type": ..., params...}`).
    def create(json : JSON::Any, path : String = "") : AudioEffect
      params = Params.new(json, path)
      type = params.string("type")
      entry = @entries[type]? || raise Error.new("Unknown effect type #{type.inspect} (known: #{types.join(", ")})", "invalid_value", params.field("type"))
      allowed = entry.properties.keys.to_set << "type"
      params.json.each_key do |key|
        raise Error.new("Unknown #{type} parameter #{key.inspect}", "invalid_value", params.field(key)) unless allowed.includes?(key)
      end
      entry.factory.call(params)
    end

    def chain(json : JSON::Any, path : String = "") : EffectChain
      list = json.as_a? || raise Error.new("An effect chain must be an array", "invalid_value", path)
      EffectChain.new(list.map_with_index { |effect, index| create(effect, "#{path}/#{index}") })
    end

    # JSON Schema for one effect object: a `oneOf` over every registered type.
    def schema : JSON::Any
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "oneOf" do
            json.array do
              types.each do |type|
                entry = @entries[type]
                json.object do
                  json.field "type", "object"
                  json.field "description", entry.description
                  json.field "required", ["type"]
                  json.field "additionalProperties", false
                  json.field "properties" do
                    json.object do
                      json.field("type") { json.object { json.field "const", type } }
                      entry.properties.each { |key, value| json.field key, value }
                    end
                  end
                end
              end
            end
          end
        end
      end)
    end

    def self.number(description : String, minimum : Float64? = nil, maximum : Float64? = nil) : JSON::Any
      hash = {"type" => JSON::Any.new("number"), "description" => JSON::Any.new(description)} of String => JSON::Any
      hash["minimum"] = JSON::Any.new(minimum) if minimum
      hash["maximum"] = JSON::Any.new(maximum) if maximum
      JSON::Any.new(hash)
    end

    private def biquad(type : String, mode : Audio::BiquadFilter::Mode, description : String) : Nil
      register(type, description, {
        "cutoff_hz" => EffectRegistry.number("Corner or center frequency in Hz", 10.0, 100_000.0),
        "q"         => EffectRegistry.number("Resonance / bandwidth (0.707 is Butterworth)", 0.01, 100.0),
        "gain_db"   => EffectRegistry.number("Gain for peaking and shelf modes", -48.0, 48.0),
      }) do |params|
        cutoff = params.float("cutoff_hz", 1000.0, 10.0, 100_000.0)
        q = params.float("q", 0.70710678, 0.01, 100.0)
        gain = params.float("gain_db", 0.0, -48.0, 48.0)
        StereoDspEffect.new(type, {"cutoff_hz" => JSON::Any.new(cutoff), "q" => JSON::Any.new(q), "gain_db" => JSON::Any.new(gain)}) do
          Audio::BiquadFilter.new(mode, cutoff, q, gain).as(Audio::Effect)
        end.as(AudioEffect)
      end
    end

    def register_builtins : Nil
      biquad("lowpass", :low_pass, "Low-pass biquad (RBJ cookbook)")
      biquad("highpass", :high_pass, "High-pass biquad (RBJ cookbook)")
      biquad("bandpass", :band_pass, "Band-pass biquad (RBJ cookbook)")
      biquad("notch", :notch, "Notch biquad (RBJ cookbook)")
      biquad("peaking", :peaking, "Peaking EQ biquad (RBJ cookbook)")
      biquad("lowshelf", :low_shelf, "Low-shelf biquad (RBJ cookbook)")
      biquad("highshelf", :high_shelf, "High-shelf biquad (RBJ cookbook)")

      register("eq", "Multi-band EQ: a series of biquad bands", {
        "bands" => JSON.parse(%({"type": "array", "description": "Biquad effects ({type, cutoff_hz, q, gain_db}) applied in order"})),
      }) do |params|
        bands = params.array("bands").map_with_index { |band, index| create(band, "#{params.field("bands")}/#{index}") }
        EqEffect.new(bands).as(AudioEffect)
      end

      register("compressor", "Feed-forward compressor", {
        "threshold_db" => EffectRegistry.number("Threshold in dBFS", -96.0, 0.0),
        "ratio"        => EffectRegistry.number("Compression ratio", 1.0, 100.0),
        "attack_ms"    => EffectRegistry.number("Attack time", 0.01, 1000.0),
        "release_ms"   => EffectRegistry.number("Release time", 0.1, 5000.0),
        "makeup_db"    => EffectRegistry.number("Makeup gain", -24.0, 48.0),
      }) do |params|
        threshold = params.float("threshold_db", -12.0, -96.0, 0.0)
        ratio = params.float("ratio", 4.0, 1.0, 100.0)
        attack = params.float("attack_ms", 5.0, 0.01, 1000.0)
        release = params.float("release_ms", 80.0, 0.1, 5000.0)
        makeup = params.float("makeup_db", 0.0, -24.0, 48.0)
        StereoDspEffect.new("compressor", {"threshold_db" => JSON::Any.new(threshold), "ratio" => JSON::Any.new(ratio),
                                           "attack_ms" => JSON::Any.new(attack), "release_ms" => JSON::Any.new(release),
                                           "makeup_db" => JSON::Any.new(makeup)}) do
          Audio::Compressor.new(threshold, ratio, attack, release, makeup).as(Audio::Effect)
        end.as(AudioEffect)
      end

      register("limiter", "Fast compressor used as a ceiling limiter", {
        "ceiling_db" => EffectRegistry.number("Ceiling in dBFS", -60.0, 0.0),
        "release_ms" => EffectRegistry.number("Release time", 1.0, 5000.0),
      }) do |params|
        ceiling = params.float("ceiling_db", -1.0, -60.0, 0.0)
        release = params.float("release_ms", 40.0, 1.0, 5000.0)
        StereoDspEffect.new("limiter", {"ceiling_db" => JSON::Any.new(ceiling), "release_ms" => JSON::Any.new(release)}) do
          Audio::Compressor.limiter(ceiling_db: ceiling, release_ms: release).as(Audio::Effect)
        end.as(AudioEffect)
      end

      register("delay", "Feedback delay with damping", {
        "delay_ms" => EffectRegistry.number("Delay time", 1.0, 5000.0),
        "feedback" => EffectRegistry.number("Feedback amount", 0.0, 0.99),
        "mix"      => EffectRegistry.number("Wet mix", 0.0, 1.0),
        "damping"  => EffectRegistry.number("High-frequency damping of repeats", 0.0, 0.95),
      }) do |params|
        delay = params.float("delay_ms", 250.0, 1.0, 5000.0)
        feedback = params.float("feedback", 0.35, 0.0, 0.99)
        mix = params.float("mix", 0.3, 0.0, 1.0)
        damping = params.float("damping", 0.2, 0.0, 0.95)
        # Repeats decay below -60 dB after log(0.001)/log(feedback) echoes.
        tail = feedback <= 0.0 ? delay * 0.001 : delay * 0.001 * (::Math.log(0.001) / ::Math.log(feedback) + 1.0)
        StereoDspEffect.new("delay", {"delay_ms" => JSON::Any.new(delay), "feedback" => JSON::Any.new(feedback),
                                      "mix" => JSON::Any.new(mix), "damping" => JSON::Any.new(damping)}, tail) do
          Audio::DelayEffect.new(delay * 0.001, feedback.to_f32, mix.to_f32, damping.to_f32).as(Audio::Effect)
        end.as(AudioEffect)
      end

      register("reverb", "Freeverb-style reverb", {
        "room_size" => EffectRegistry.number("Room size", 0.0, 1.0),
        "damping"   => EffectRegistry.number("High-frequency damping", 0.0, 1.0),
        "mix"       => EffectRegistry.number("Wet mix", 0.0, 1.0),
      }) do |params|
        room = params.float("room_size", 0.6, 0.0, 1.0)
        damping = params.float("damping", 0.4, 0.0, 1.0)
        mix = params.float("mix", 0.25, 0.0, 1.0)
        StereoDspEffect.new("reverb", {"room_size" => JSON::Any.new(room), "damping" => JSON::Any.new(damping),
                                       "mix" => JSON::Any.new(mix)}, 1.0 + room * 4.0) do
          Audio::ReverbEffect.new(room.to_f32, damping.to_f32, mix.to_f32).as(Audio::Effect)
        end.as(AudioEffect)
      end

      register("gain", "Constant gain", {"db" => EffectRegistry.number("Gain in dB", -96.0, 48.0)}) do |params|
        GainEffect.new(params.float("db", 0.0, -96.0, 48.0)).as(AudioEffect)
      end

      register("dc_blocker", "One-pole DC-blocking high-pass", {"cutoff_hz" => EffectRegistry.number("Corner frequency", 0.1, 200.0)}) do |params|
        DcBlockerEffect.new(params.float("cutoff_hz", 10.0, 0.1, 200.0)).as(AudioEffect)
      end

      register("noise_gate", "Downward noise gate with hold", {
        "threshold_db" => EffectRegistry.number("Open threshold in dBFS", -120.0, 0.0),
        "attack_ms"    => EffectRegistry.number("Opening time", 0.0, 1000.0),
        "hold_ms"      => EffectRegistry.number("Time held open after the signal drops", 0.0, 5000.0),
        "release_ms"   => EffectRegistry.number("Closing time", 0.0, 5000.0),
        "floor_db"     => EffectRegistry.number("Gain while closed", -120.0, 0.0),
      }) do |params|
        NoiseGateEffect.new(params.float("threshold_db", -50.0, -120.0, 0.0), params.float("attack_ms", 1.0, 0.0, 1000.0),
          params.float("hold_ms", 20.0, 0.0, 5000.0), params.float("release_ms", 80.0, 0.0, 5000.0),
          params.float("floor_db", -80.0, -120.0, 0.0)).as(AudioEffect)
      end
    end
  end

  # A series of biquad bands acting as one effect (`"eq"`).
  class EqEffect < AudioEffect
    getter bands : Array(AudioEffect)

    def initialize(@bands : Array(AudioEffect))
    end

    def type : String
      "eq"
    end

    def params : Hash(String, JSON::Any)
      {"bands" => JSON::Any.new(@bands.map(&.to_any))}
    end

    def reset : Nil
      @bands.each(&.reset)
    end

    def process(buffer : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      @bands.each(&.process(buffer, channels, sample_rate))
    end
  end

  # Effects applied in order, offline over a `SampleBuffer`.
  class EffectChain
    getter effects : Array(AudioEffect)

    CHUNK_FRAMES = 1024

    def initialize(@effects : Array(AudioEffect) = [] of AudioEffect)
    end

    def tail_seconds : Float64
      @effects.sum(&.tail_seconds)
    end

    def reset : Nil
      @effects.each(&.reset)
    end

    # Processes interleaved *samples* in place in `CHUNK_FRAMES` chunks,
    # from a reset state.
    def process(samples : Slice(Float32), channels : Int32, sample_rate : Int32) : Nil
      reset
      step = CHUNK_FRAMES * channels
      offset = 0
      while offset < samples.size
        chunk = samples[offset, {step, samples.size - offset}.min]
        @effects.each(&.process(chunk, channels, sample_rate))
        offset += chunk.size
      end
    end

    # Processes frames `[start, start + count)` of *buffer*. With *tail*
    # and a range that reaches the end of the buffer, the buffer grows by
    # the chain's `#tail_seconds` so reverb and delay ring out; a range
    # that ends earlier is cut at its end.
    def render(buffer : SampleBuffer, start : Int32 = 0, count : Int32 = buffer.frames - start, tail : Bool = false) : SampleBuffer
      extra = tail && start + count == buffer.frames ? (tail_seconds * buffer.sample_rate).ceil.to_i : 0
      samples = Slice(Float32).new((count + extra) * buffer.channels, 0_f32)
      buffer.read(start, count).copy_to(samples)
      process(samples, buffer.channels, buffer.sample_rate)
      buffer.replace(start, count, SampleBuffer.from_interleaved(samples, buffer.channels, buffer.sample_rate))
    end

    def to_any : JSON::Any
      JSON::Any.new(@effects.map(&.to_any))
    end
  end

  # Adapts an `AudioEffect` to the `audio` shard's stereo `Audio::Effect`, so
  # an effect authored for offline editing can be inserted on a live
  # `Audio::Mixer` bus unchanged.
  class LiveEffect < Audio::Effect
    getter effect : AudioEffect

    def initialize(@effect : AudioEffect)
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if bypassed?
      @effect.process(buffer, 2, sample_rate)
    end

    def reset : Nil
      @effect.reset
    end
  end
end
