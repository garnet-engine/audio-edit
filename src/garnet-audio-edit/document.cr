module Garnet::AudioEdit
  # A named position in the rendered audio.
  record Marker, id : String, frame : Int32, name : String? = nil do
    def to_any : JSON::Any
      hash = {"id" => JSON::Any.new(id), "frame" => JSON::Any.new(frame.to_i64)}
      name.try { |value| hash["name"] = JSON::Any.new(value) }
      JSON::Any.new(hash)
    end
  end

  # A named range `[start, end)` of the rendered audio.
  record Region, id : String, start : Int32, end : Int32, name : String? = nil do
    def to_any : JSON::Any
      hash = {"id" => JSON::Any.new(id), "start" => JSON::Any.new(start.to_i64), "end" => JSON::Any.new(self.end.to_i64)}
      name.try { |value| hash["name"] = JSON::Any.new(value) }
      JSON::Any.new(hash)
    end
  end

  # Loop points `[start, end)` of the rendered audio.
  record LoopPoints, start : Int32, end : Int32 do
    def to_any : JSON::Any
      JSON::Any.new({"start" => JSON::Any.new(start.to_i64), "end" => JSON::Any.new(self.end.to_i64)})
    end
  end

  # A non-destructive sound edit: source takes (lossless side files, FLAC
  # by default) plus an ordered list of `EditOp`s that renders
  # deterministically, with markers, regions and loop points on the result.
  #
  # ```json
  # {
  #   "format": "garnet-audio-edit-v1",
  #   "sample_rate": 48000, "channels": 1,
  #   "takes": {"take3": {"file": "takes/door_take3.flac"}},
  #   "edits": [
  #     {"op": "insert_take", "take": "take3"},
  #     {"op": "trim", "start": 12800, "end": 43200},
  #     {"op": "fade_out", "length": 4800, "curve": "exponential"},
  #     {"op": "normalize", "lufs": -16}
  #   ],
  #   "markers": [{"id": "hit", "frame": 210}],
  #   "regions": [{"id": "body", "start": 0, "end": 9600, "name": "Body"}],
  #   "loop": {"start": 2400, "end": 28800}
  # }
  # ```
  #
  # It follows the `Garnet::SceneData::AssetDocument` contract without
  # depending on `scene-data`: `#apply_json` applies a batch of typed JSON
  # operations atomically and returns their inverse, `#revision` advances
  # on every edit, undo and redo, `#validate` raises `Error` with a code and
  # path, and `#tree` is the JSON written to disk. An editor mode wraps it
  # in an `AssetDocument` subclass by forwarding those calls, with
  # `.document_schema` and `.operations_schema` for its `DocumentType`.
  #
  # Operations (each returns its exact inverse):
  #
  # - any `EditOp` (`{"op": "trim", ...}`) appends it to `edits`;
  # - `insert_edit {index, edit}`, `set_edit {index, edit}`,
  #   `remove_edit {index}`, `move_edit {from, to}`;
  # - `add_take {name, file}`, `set_take {name, file}`, `remove_take {name}`;
  # - `add_marker {id, frame, name?, snap?}`, `set_marker {id, frame?, name?, snap?}`, `remove_marker {id}`;
  # - `add_region {id, start, end, name?, snap?}`, `set_region {...}`, `remove_region {id}`;
  # - `set_loop {start, end, snap?}`, `clear_loop`;
  # - `set_format {sample_rate?, channels?}`.
  #
  # With `"snap": true`, positions move to the nearest zero crossing of the
  # current render (within 10 ms) before they are stored, so the stored
  # value is what replays.
  #
  # Marker, region and loop positions are frames of the rendered output.
  # Edit ops do not move them; a mode that cuts audio before a marker
  # updates the marker in the same batch.
  class EditDocument
    FORMAT = "garnet-audio-edit-v1"
    KIND   = "sound_edit"

    # The document's editable state. Copies are cheap: edits are kept as
    # JSON and parsed on demand.
    class State
      property sample_rate : Int32
      property channels : Int32
      property takes : Hash(String, String)
      property edits : Array(JSON::Any)
      property markers : Array(Marker)
      property regions : Array(Region)
      property loop : LoopPoints?

      def initialize(@sample_rate : Int32, @channels : Int32, @takes = {} of String => String, @edits = [] of JSON::Any,
                     @markers = [] of Marker, @regions = [] of Region, @loop : LoopPoints? = nil)
      end

      def copy : State
        State.new(@sample_rate, @channels, @takes.dup, @edits.dup, @markers.dup, @regions.dup, @loop)
      end
    end

    getter revision : UInt64 = 0_u64
    getter renderer : Renderer
    # The ops (and through them the effects) this document accepts.
    getter registry : OpRegistry
    getter state : State
    @undo = [] of {State, State}
    @redo = [] of {State, State}
    @rendered : {UInt64, SampleBuffer}? = nil

    def initialize(@state : State, @renderer : Renderer = Renderer.new, @registry : OpRegistry = OpRegistry.standard)
    end

    # A new empty document.
    def self.blank(sample_rate : Int32 = Audio::SAMPLE_RATE, channels : Int32 = 1, renderer : Renderer = Renderer.new,
                   registry : OpRegistry = OpRegistry.standard) : EditDocument
      AudioEdit.check_format(channels, sample_rate)
      new(State.new(sample_rate, channels), renderer, registry)
    end

    # Parses a document from JSON text or a parsed tree. Rendering is not
    # attempted here; call `#validate` for that.
    def self.parse(source : String | JSON::Any, renderer : Renderer = Renderer.new,
                   registry : OpRegistry = OpRegistry.standard) : EditDocument
      tree = source.is_a?(String) ? JSON.parse(source) : source
      params = Params.new(tree, "")
      format = params.string("format", FORMAT)
      raise Error.new("Unsupported format #{format.inspect} (expected #{FORMAT})", "invalid_value", "/format") unless format == FORMAT
      rate = params.int("sample_rate", nil, 1_000, 768_000)
      channels = params.int("channels", nil, 1, MAX_CHANNELS)
      state = State.new(rate, channels)
      if takes = tree["takes"]?
        (takes.as_h? || raise Error.new("takes must be an object", "invalid_value", "/takes")).each do |name, take|
          state.takes[name] = Params.new(take, "/takes/#{name}").string("file")
        end
      end
      state.edits = tree["edits"]?.try { |edits| edits.as_a? || raise Error.new("edits must be an array", "invalid_value", "/edits") } || [] of JSON::Any
      state.edits.each_with_index { |edit, index| registry.parse(edit, "/edits/#{index}") }
      state.markers = (tree["markers"]?.try(&.as_a?) || [] of JSON::Any).map_with_index do |marker, index|
        p = Params.new(marker, "/markers/#{index}")
        Marker.new(p.string("id"), p.int("frame", nil, 0), p.string?("name"))
      end
      state.regions = (tree["regions"]?.try(&.as_a?) || [] of JSON::Any).map_with_index do |region, index|
        p = Params.new(region, "/regions/#{index}")
        Region.new(p.string("id"), p.int("start", nil, 0), p.int("end", nil, 0), p.string?("name"))
      end
      if (loop = tree["loop"]?) && !loop.raw.nil?
        p = Params.new(loop, "/loop")
        state.loop = LoopPoints.new(p.int("start", nil, 0), p.int("end", nil, 0))
      end
      document = new(state, renderer, registry)
      document.validate(render: false)
      document
    end

    def self.load(path : String | Path, loader : Renderer::Loader? = nil,
                  registry : OpRegistry = OpRegistry.standard) : EditDocument
      parse(File.read(path), Renderer.new(File.dirname(path.to_s), loader), registry)
    end

    def kind : String
      KIND
    end

    def sample_rate : Int32
      @state.sample_rate
    end

    def channels : Int32
      @state.channels
    end

    def takes : Hash(String, String)
      @state.takes
    end

    def markers : Array(Marker)
      @state.markers
    end

    def regions : Array(Region)
      @state.regions
    end

    def loop : LoopPoints?
      @state.loop
    end

    # The edit list, parsed.
    def edits : Array(EditOp)
      parse_edits(@state)
    end

    # The rendered audio, cached per revision.
    def render : SampleBuffer
      if (cached = @rendered) && cached[0] == @revision
        return cached[1]
      end
      buffer = render_state(@state)
      @rendered = {@revision, buffer}
      buffer
    end

    # The buffer after the first *count* edits (for showing an op's input).
    def render_prefix(count : Int32) : SampleBuffer
      @renderer.prefix(@state.sample_rate, @state.channels, @state.takes, edits, count.clamp(0, @state.edits.size))
    end

    def tree : JSON::Any
      hash = {
        "format"      => JSON::Any.new(FORMAT),
        "sample_rate" => JSON::Any.new(@state.sample_rate.to_i64),
        "channels"    => JSON::Any.new(@state.channels.to_i64),
        "takes"       => JSON::Any.new(@state.takes.to_a.sort_by!(&.[0]).to_h.transform_values { |file| JSON::Any.new({"file" => JSON::Any.new(file)}) }),
        "edits"       => JSON::Any.new(@state.edits.dup),
        "markers"     => JSON::Any.new(@state.markers.map(&.to_any)),
        "regions"     => JSON::Any.new(@state.regions.map(&.to_any)),
      }
      @state.loop.try { |loop| hash["loop"] = loop.to_any }
      JSON::Any.new(hash)
    end

    def to_json : String
      tree.to_pretty_json + "\n"
    end

    def to_json(json : JSON::Builder) : Nil
      tree.to_json(json)
    end

    # Writes the document atomically.
    def save(path : String | Path) : Nil
      AudioFile.write_atomic(path, to_json)
    end

    # Encodes *buffer* as a FLAC side file `takes/<name>.flac` (relative to
    # the renderer's base directory), written atomically, and returns the
    # `add_take` operation that references it. Nothing changes in the
    # document until that operation is applied.
    def write_take(name : String, buffer : SampleBuffer, bits : Int32 = 24, directory : String = "takes") : JSON::Any
      raise Error.new("Take names must be non-empty without path separators", "invalid_value", "/name") if name.empty? || name.includes?('/') || name.includes?('\\')
      relative = "#{directory}/#{name}.flac"
      AudioFile.write_atomic(Path[relative].expand(@renderer.base_dir), Flac.encode(buffer, bits))
      @renderer.invalidate_take(relative)
      JSON::Any.new({"op" => JSON::Any.new("add_take"), "name" => JSON::Any.new(name), "file" => JSON::Any.new(relative)})
    end

    # Applies *operations* as one atomic, undoable edit and returns the
    # inverse operations (apply them to undo).
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise Error.new("Document is at revision #{@revision}, not #{expected_revision}", "revision_conflict")
      end
      working = @state.copy
      inverses = [] of JSON::Any
      operations.each_with_index do |operation, index|
        inverses.unshift(apply_one(working, operation, "/#{index}"))
      end
      check(working, render: true)
      @undo << {@state, working}
      @redo.clear
      @state = working
      @revision += 1
      inverses
    end

    def validate(render : Bool = true) : Nil
      check(@state, render)
    end

    def undo : Bool
      entry = @undo.pop? || return false
      @redo << entry
      @state = entry[0]
      @revision += 1
      true
    end

    def redo : Bool
      entry = @redo.pop? || return false
      @undo << entry
      @state = entry[1]
      @revision += 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    def metadata : Hash(String, JSON::Any)
      buffer = render
      {"frames" => JSON::Any.new(buffer.frames.to_i64), "rendered_sample_rate" => JSON::Any.new(buffer.sample_rate.to_i64),
       "rendered_channels" => JSON::Any.new(buffer.channels.to_i64), "checksum" => JSON::Any.new(buffer.checksum.to_s(16))}
    end

    private def render_state(state : State) : SampleBuffer
      @renderer.render(state.sample_rate, state.channels, state.takes, parse_edits(state))
    end

    private def parse_edits(state : State) : Array(EditOp)
      state.edits.map_with_index { |edit, index| @registry.parse(edit, "/edits/#{index}") }
    end

    private def check(state : State, render : Bool) : Nil
      ids = Set(String).new
      state.markers.each_with_index do |marker, index|
        raise Error.new("Duplicate marker id #{marker.id.inspect}", "duplicate_id", "/markers/#{index}/id") unless ids.add?(marker.id)
      end
      ids.clear
      state.regions.each_with_index do |region, index|
        raise Error.new("Duplicate region id #{region.id.inspect}", "duplicate_id", "/regions/#{index}/id") unless ids.add?(region.id)
        raise Error.new("Region end must be > start", "invalid_value", "/regions/#{index}/end") unless region.end > region.start
      end
      if (loop = state.loop) && loop.end <= loop.start
        raise Error.new("Loop end must be > start", "invalid_value", "/loop/end")
      end
      edits = parse_edits(state)
      edits.each_with_index do |edit, index|
        if edit.is_a?(Ops::InsertTake) && !state.takes.has_key?(edit.take)
          raise Error.new("Unknown take #{edit.take.inspect}", "unknown_take", "/edits/#{index}/take")
        end
      end
      render_state(state) if render
    end

    private def apply_one(state : State, operation : JSON::Any, path : String) : JSON::Any
      params = Params.new(operation, path)
      op = params.string("op")
      if @registry.op?(op)
        @registry.parse(operation, path)
        state.edits << operation
        return inverse("remove_edit", index: state.edits.size - 1)
      end
      case op
      when "insert_edit", "set_edit", "remove_edit", "move_edit" then apply_edit_list(state, params, op)
      when "add_take", "set_take", "remove_take"                 then apply_take(state, params, op)
      when "add_marker", "set_marker", "remove_marker"           then apply_marker(state, params, op)
      when "add_region", "set_region", "remove_region"           then apply_region(state, params, op)
      when "set_loop", "clear_loop", "set_format"                then apply_settings(state, params, op)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def apply_edit_list(state : State, params : Params, op : String) : JSON::Any
      case op
      when "insert_edit"
        index = params.int("index", nil, 0, state.edits.size)
        edit = params.json["edit"]? || raise Error.new("Missing edit", "invalid_value", params.field("edit"))
        @registry.parse(edit, params.field("edit"))
        state.edits.insert(index, edit)
        inverse("remove_edit", index: index)
      when "set_edit"
        index = edit_index(params, state)
        edit = params.json["edit"]? || raise Error.new("Missing edit", "invalid_value", params.field("edit"))
        @registry.parse(edit, params.field("edit"))
        old = state.edits[index]
        state.edits[index] = edit
        inverse("set_edit", index: index, edit: old)
      when "remove_edit"
        index = edit_index(params, state)
        old = state.edits.delete_at(index)
        inverse("insert_edit", index: index, edit: old)
      when "move_edit"
        from = params.int("from", nil, 0, state.edits.size - 1)
        to = params.int("to", nil, 0, state.edits.size - 1)
        state.edits.insert(to, state.edits.delete_at(from))
        inverse("move_edit", from: to, to: from)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def apply_take(state : State, params : Params, op : String) : JSON::Any
      case op
      when "add_take"
        name = params.string("name")
        raise Error.new("Take #{name.inspect} already exists", "duplicate_id", params.field("name")) if state.takes.has_key?(name)
        state.takes[name] = params.string("file")
        inverse("remove_take", name: name)
      when "set_take"
        name = take_name(params, state)
        old = state.takes[name]
        state.takes[name] = params.string("file")
        inverse("set_take", name: name, file: old)
      when "remove_take"
        name = take_name(params, state)
        old = state.takes.delete(name) || raise Error.new("Unknown take #{name.inspect}", "unknown_take", params.field("name"))
        inverse("add_take", name: name, file: old)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def apply_marker(state : State, params : Params, op : String) : JSON::Any
      case op
      when "add_marker"
        id = params.string("id")
        raise Error.new("Marker #{id.inspect} already exists", "duplicate_id", params.field("id")) if state.markers.any? { |marker| marker.id == id }
        state.markers << Marker.new(id, position(params, state, "frame"), params.string?("name"))
        inverse("remove_marker", id: id)
      when "set_marker"
        index = marker_index(params, state)
        old = state.markers[index]
        frame = params.has?("frame") ? position(params, state, "frame") : old.frame
        name = params.json.has_key?("name") ? params.string?("name") : old.name
        state.markers[index] = Marker.new(old.id, frame, name)
        inverse("set_marker", id: old.id, frame: old.frame.to_i64, name: nullable(old.name))
      when "remove_marker"
        index = marker_index(params, state)
        old = state.markers.delete_at(index)
        inverse("add_marker", id: old.id, frame: old.frame.to_i64, name: old.name)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def apply_region(state : State, params : Params, op : String) : JSON::Any
      case op
      when "add_region"
        id = params.string("id")
        raise Error.new("Region #{id.inspect} already exists", "duplicate_id", params.field("id")) if state.regions.any? { |region| region.id == id }
        state.regions << Region.new(id, position(params, state, "start"), position(params, state, "end"), params.string?("name"))
        inverse("remove_region", id: id)
      when "set_region"
        index = region_index(params, state)
        old = state.regions[index]
        start = params.has?("start") ? position(params, state, "start") : old.start
        finish = params.has?("end") ? position(params, state, "end") : old.end
        name = params.json.has_key?("name") ? params.string?("name") : old.name
        state.regions[index] = Region.new(old.id, start, finish, name)
        inverse("set_region", id: old.id, start: old.start.to_i64, end: old.end.to_i64, name: nullable(old.name))
      when "remove_region"
        index = region_index(params, state)
        old = state.regions.delete_at(index)
        inverse("add_region", id: old.id, start: old.start.to_i64, end: old.end.to_i64, name: old.name)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def apply_settings(state : State, params : Params, op : String) : JSON::Any
      case op
      when "set_loop"
        old = state.loop
        state.loop = LoopPoints.new(position(params, state, "start"), position(params, state, "end"))
        old ? inverse("set_loop", start: old.start.to_i64, end: old.end.to_i64) : inverse("clear_loop")
      when "clear_loop"
        old = state.loop
        state.loop = nil
        old ? inverse("set_loop", start: old.start.to_i64, end: old.end.to_i64) : inverse("clear_loop")
      when "set_format"
        old_rate, old_channels = state.sample_rate, state.channels
        state.sample_rate = params.int("sample_rate", state.sample_rate, 1_000, 768_000)
        state.channels = params.int("channels", state.channels, 1, MAX_CHANNELS)
        inverse("set_format", sample_rate: old_rate.to_i64, channels: old_channels.to_i64)
      else
        raise Error.new("Unknown operation #{op.inspect}", "invalid_op", params.field("op"))
      end
    end

    private def inverse(op : String, **fields) : JSON::Any
      hash = {"op" => JSON::Any.new(op)}
      fields.each do |key, value|
        next if value.nil? && key.to_s == "name"
        hash[key.to_s] = value.is_a?(JSON::Any) ? value : JSON::Any.new(value)
      end
      JSON::Any.new(hash)
    end

    private def nullable(value : String?) : JSON::Any
      value ? JSON::Any.new(value) : JSON::Any.new(nil)
    end

    private def edit_index(params : Params, state : State) : Int32
      raise Error.new("The edit list is empty", "out_of_range", params.field("index")) if state.edits.empty?
      params.int("index", nil, 0, state.edits.size - 1)
    end

    private def take_name(params : Params, state : State) : String
      name = params.string("name")
      raise Error.new("Unknown take #{name.inspect}", "unknown_take", params.field("name")) unless state.takes.has_key?(name)
      name
    end

    private def marker_index(params : Params, state : State) : Int32
      id = params.string("id")
      state.markers.index { |marker| marker.id == id } || raise Error.new("Unknown marker #{id.inspect}", "unknown_id", params.field("id"))
    end

    private def region_index(params : Params, state : State) : Int32
      id = params.string("id")
      state.regions.index { |region| region.id == id } || raise Error.new("Unknown region #{id.inspect}", "unknown_id", params.field("id"))
    end

    # Reads frame field *key*, snapping it to the nearest zero crossing of
    # *state*'s render when the operation has `"snap": true`.
    private def position(params : Params, state : State, key : String) : Int32
      frame = params.int(key, nil, 0)
      return frame unless params.bool("snap", false)
      buffer = render_state(state)
      return frame if buffer.empty? || frame >= buffer.frames
      Analysis.nearest_zero_crossing(buffer, frame, {buffer.sample_rate // 100, 1}.max)
    end

    # JSON Schema of the document.
    def self.document_schema(registry : OpRegistry = OpRegistry.standard) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet sound edit",
          "type": "object",
          "required": ["format", "sample_rate", "channels"],
          "properties": {
            "format": {"const": "#{FORMAT}"},
            "sample_rate": {"type": "integer", "minimum": 1000, "maximum": 768000},
            "channels": {"type": "integer", "minimum": 1, "maximum": #{MAX_CHANNELS}},
            "takes": {"type": "object", "additionalProperties": {"type": "object", "required": ["file"],
              "properties": {"file": {"type": "string"}}}},
            "edits": {"type": "array", "items": #{registry.schema.to_json}},
            "markers": {"type": "array", "items": {"type": "object", "required": ["id", "frame"],
              "properties": {"id": {"type": "string"}, "frame": {"type": "integer", "minimum": 0}, "name": {"type": "string"}}}},
            "regions": {"type": "array", "items": {"type": "object", "required": ["id", "start", "end"],
              "properties": {"id": {"type": "string"}, "start": {"type": "integer", "minimum": 0},
                "end": {"type": "integer", "minimum": 0}, "name": {"type": "string"}}}},
            "loop": {"type": "object", "required": ["start", "end"],
              "properties": {"start": {"type": "integer", "minimum": 0}, "end": {"type": "integer", "minimum": 0}}}
          }
        }
        JSON
    end

    # JSON Schema of the operations `#apply_json` accepts.
    def self.operations_schema(registry : OpRegistry = OpRegistry.standard) : JSON::Any
      frame = %({"type": "integer", "minimum": 0})
      document_ops = {
        "insert_edit"   => %({"index": {"type": "integer", "minimum": 0}, "edit": {"type": "object"}}),
        "set_edit"      => %({"index": {"type": "integer", "minimum": 0}, "edit": {"type": "object"}}),
        "remove_edit"   => %({"index": {"type": "integer", "minimum": 0}}),
        "move_edit"     => %({"from": {"type": "integer", "minimum": 0}, "to": {"type": "integer", "minimum": 0}}),
        "add_take"      => %({"name": {"type": "string"}, "file": {"type": "string"}}),
        "set_take"      => %({"name": {"type": "string"}, "file": {"type": "string"}}),
        "remove_take"   => %({"name": {"type": "string"}}),
        "add_marker"    => %({"id": {"type": "string"}, "frame": #{frame}, "name": {"type": "string"}, "snap": {"type": "boolean"}}),
        "set_marker"    => %({"id": {"type": "string"}, "frame": #{frame}, "name": {"type": ["string", "null"]}, "snap": {"type": "boolean"}}),
        "remove_marker" => %({"id": {"type": "string"}}),
        "add_region"    => %({"id": {"type": "string"}, "start": #{frame}, "end": #{frame}, "name": {"type": "string"}, "snap": {"type": "boolean"}}),
        "set_region"    => %({"id": {"type": "string"}, "start": #{frame}, "end": #{frame}, "name": {"type": ["string", "null"]}, "snap": {"type": "boolean"}}),
        "remove_region" => %({"id": {"type": "string"}}),
        "set_loop"      => %({"start": #{frame}, "end": #{frame}, "snap": {"type": "boolean"}}),
        "clear_loop"    => %({}),
        "set_format"    => %({"sample_rate": {"type": "integer"}, "channels": {"type": "integer"}}),
      }
      edit_schema = registry.schema
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "type", "array"
          json.field "items" do
            json.object do
              json.field "oneOf" do
                json.array do
                  document_ops.each do |name, properties|
                    json.object do
                      json.field "type", "object"
                      json.field "required", ["op"]
                      json.field "properties" do
                        json.object do
                          json.field("op") { json.object { json.field "const", name } }
                          JSON.parse(properties).as_h.each { |key, value| json.field key, value }
                        end
                      end
                    end
                  end
                  edit_schema["oneOf"].as_a.each(&.to_json(json))
                end
              end
            end
          end
        end
      end)
    end
  end
end
