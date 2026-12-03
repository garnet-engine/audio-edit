require "./spec_helper"

private def ops(json : String) : Array(JSON::Any)
  JSON.parse(json).as_a
end

private def document(takes : MemoryTakes) : AE::EditDocument
  takes.buffers["takes/a.flac"] = SpecSignals.noise(20_000, seed: 11)
  takes.buffers["takes/b.flac"] = SpecSignals.noise(8_000, seed: 22)
  doc = AE::EditDocument.blank(48_000, 1, takes.renderer)
  doc.apply_json(ops(%([{"op": "add_take", "name": "a", "file": "takes/a.flac"}, {"op": "add_take", "name": "b", "file": "takes/b.flac"}, {"op": "insert_take", "take": "a"}])))
  doc
end

# A chain of ops whose arithmetic is exact in IEEE floats (no libm calls),
# so its checksum is the same on every platform.
PORTABLE_EDITS = %([ {"op": "insert_take", "take": "a"}, {"op": "insert_take", "take": "b", "at": 5000, "source_start": 100, "length": 3000}, {"op": "cut", "start": 1000, "end": 2500}, {"op": "paste", "at": 15000}, {"op": "reverse", "start": 200, "end": 9000}, {"op": "insert_silence", "at": 7, "length": 4100}, {"op": "invert", "start": 9000}, {"op": "fade_in", "length": 2000}, {"op": "fade_out", "length": 3000}, {"op": "silence", "start": 12000, "end": 12100}, {"op": "trim", "start": 50, "end": 20000} ])

describe AE::EditDocument do
  it "renders an edit list deterministically, with a portable checksum" do
    takes = MemoryTakes.new
    takes.buffers["takes/a.flac"] = SpecSignals.noise(20_000, seed: 11)
    takes.buffers["takes/b.flac"] = SpecSignals.noise(8_000, seed: 22)
    source = %({"format": "garnet-audio-edit-v1", "sample_rate": 48000, "channels": 1, "takes": {"a": {"file": "takes/a.flac"}, "b": {"file": "takes/b.flac"}}, "edits": #{PORTABLE_EDITS}})
    first = AE::EditDocument.parse(source, takes.renderer).render
    first.frames.should eq 19_950
    first.checksum.should eq 0x8dbd86af422698a1_u64
    second = AE::EditDocument.parse(source, MemoryTakes.new.tap(&.buffers.merge!(takes.buffers)).renderer).render
    second.checksum.should eq first.checksum
  end

  it "renders DSP-heavy lists identically every time and after a JSON round trip" do
    takes = MemoryTakes.new
    doc = document(takes)
    doc.apply_json(ops(%([{"op": "pitch_shift", "semitones": 3}, {"op": "effects", "chain": [{"type": "highpass", "cutoff_hz": 80}, {"type": "reverb"}], "tail": true}, {"op": "resample", "rate": 44100}, {"op": "normalize", "lufs": -18}])))
    checksum = doc.render.checksum
    reopened = AE::EditDocument.parse(doc.to_json, MemoryTakes.new.tap(&.buffers.merge!(takes.buffers)).renderer)
    reopened.render.checksum.should eq checksum
    reopened.tree.should eq doc.tree
  end

  it "returns exact inverses for every document operation" do
    takes = MemoryTakes.new
    doc = document(takes)
    doc.apply_json(ops(%([{"op": "gain", "db": -1}, {"op": "insert_silence", "at": 0, "length": 5}])))
    batches = [
      %([{"op": "gain", "db": -3}]),
      %([{"op": "insert_edit", "index": 0, "edit": {"op": "insert_silence", "at": 0, "length": 10}}]),
      %([{"op": "set_edit", "index": 0, "edit": {"op": "insert_silence", "at": 0, "length": 20}}]),
      %([{"op": "move_edit", "from": 0, "to": 1}]),
      %([{"op": "remove_edit", "index": 1}]),
      %([{"op": "set_take", "name": "b", "file": "takes/a.flac"}]),
      %([{"op": "add_take", "name": "c", "file": "takes/b.flac"}]),
      %([{"op": "remove_take", "name": "c"}]),
      %([{"op": "add_marker", "id": "m1", "frame": 100, "name": "Hit"}]),
      %([{"op": "set_marker", "id": "m1", "frame": 200, "name": null}]),
      %([{"op": "remove_marker", "id": "m1"}]),
      %([{"op": "add_region", "id": "r1", "start": 0, "end": 500, "name": "Attack"}]),
      %([{"op": "set_region", "id": "r1", "end": 900}]),
      %([{"op": "remove_region", "id": "r1"}]),
      %([{"op": "set_loop", "start": 100, "end": 5000}]),
      %([{"op": "set_loop", "start": 200, "end": 6000}]),
      %([{"op": "clear_loop"}]),
      %([{"op": "set_format", "channels": 2, "sample_rate": 44100}]),
      %([{"op": "gain", "db": 2}, {"op": "add_marker", "id": "x", "frame": 1}, {"op": "set_loop", "start": 0, "end": 10}]),
    ]
    batches.each do |batch|
      before = doc.tree
      before_checksum = doc.render.checksum
      inverse = doc.apply_json(ops(batch))
      after = doc.tree
      after.should_not eq before
      redo = doc.apply_json(inverse)
      doc.tree.should eq before
      doc.render.checksum.should eq before_checksum
      # The inverse of the inverse re-applies the batch; keep that state for the next batch.
      doc.apply_json(redo)
      doc.tree.should eq after
    end
  end

  it "undoes and redoes, advancing the revision, and reuses cached renders" do
    takes = MemoryTakes.new
    doc = document(takes)
    revision = doc.revision
    original = doc.render
    takes.loads.should eq 1
    doc.apply_json(ops(%([{"op": "reverse"}])))
    doc.render.frames.should eq original.frames
    doc.revision.should eq revision + 1
    doc.can_undo?.should be_true
    doc.undo.should be_true
    doc.revision.should eq revision + 2
    doc.render.should be original # prefix cache hit: no re-render
    doc.redo.should be_true
    doc.render.same_samples?(original).should be_false
    doc.redo.should be_false
    takes.loads.should eq 1
  end

  it "keeps copy-on-write blocks shared between undo states" do
    takes = MemoryTakes.new
    doc = document(takes)
    before = doc.render
    doc.apply_json(ops(%([{"op": "gain", "db": 3, "start": 0, "end": 100}])))
    after = doc.render
    after.blocks[1].should be before.blocks[1]
    after.blocks[0].should_not be before.blocks[0]
  end

  it "applies batches atomically and checks revisions" do
    takes = MemoryTakes.new
    doc = document(takes)
    tree = doc.tree
    revision = doc.revision
    error = expect_raises(AE::Error) { doc.apply_json(ops(%([{"op": "gain", "db": 1}, {"op": "trim", "start": 0, "end": 999999}]))) }
    error.code.should eq "out_of_range"
    error.path.should eq "/edits/2/end"
    doc.tree.should eq tree
    doc.revision.should eq revision
    error = expect_raises(AE::Error) { doc.apply_json(ops(%([{"op": "gain", "db": 1}])), expected_revision: revision + 5) }
    error.code.should eq "revision_conflict"
    error = expect_raises(AE::Error) { doc.apply_json(ops(%([{"op": "remove_take", "name": "a"}]))) }
    error.code.should eq "unknown_take"
    error = expect_raises(AE::Error) { doc.apply_json(ops(%([{"op": "add_marker", "id": "m", "frame": 1}, {"op": "add_marker", "id": "m", "frame": 2}]))) }
    error.code.should eq "duplicate_id"
    expect_raises(AE::Error, /Unknown operation/) { doc.apply_json(ops(%([{"op": "frobnicate"}]))) }
    doc.tree.should eq tree
  end

  it "snaps markers, regions and loop points to zero crossings" do
    takes = MemoryTakes.new
    takes.buffers["tone.flac"] = SpecSignals.sine(100.0, 1.0)
    doc = AE::EditDocument.blank(48_000, 1, takes.renderer)
    doc.apply_json(ops(%([{"op": "add_take", "name": "t", "file": "tone.flac"}, {"op": "insert_take", "take": "t"}])))
    doc.apply_json(ops(%([{"op": "set_loop", "start": 230, "end": 4810, "snap": true}, {"op": "add_marker", "id": "m", "frame": 1000, "snap": true}])))
    doc.loop.should eq AE::LoopPoints.new(240, 4800)
    doc.markers.first.frame.should eq 960
  end

  it "writes takes as FLAC side files and saves atomically" do
    dir = File.tempname("audio-edit-doc")
    Dir.mkdir_p(dir)
    begin
      doc = AE::EditDocument.blank(48_000, 2, AE::Renderer.new(dir))
      take = SpecSignals.noise(5_000, channels: 2)
      add = doc.write_take("take1", take, bits: 24)
      add["file"].as_s.should eq "takes/take1.flac"
      File.exists?(File.join(dir, "takes/take1.flac")).should be_true
      doc.apply_json([add] + ops(%([{"op": "insert_take", "take": "take1"}])))
      rendered = doc.render
      rendered.read.should eq take.read.map { |sample| AE::Pcm.dequantize(AE::Pcm.quantize(sample, 24), 24) }
      path = File.join(dir, "door.sound.json")
      doc.save(path)
      loaded = AE::EditDocument.load(path)
      loaded.render.checksum.should eq rendered.checksum
      Dir.children(dir).sort.should eq ["door.sound.json", "takes"]
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "validates parsed documents" do
    expect_raises(AE::Error, /Unsupported format/) { AE::EditDocument.parse(%({"format": "x", "sample_rate": 48000, "channels": 1})) }
    error = expect_raises(AE::Error) { AE::EditDocument.parse(%({"sample_rate": 48000, "channels": 1, "edits": [{"op": "insert_take", "take": "nope"}]})) }
    error.code.should eq "unknown_take"
    error.path.should eq "/edits/0/take"
    error = expect_raises(AE::Error) { AE::EditDocument.parse(%({"sample_rate": 48000, "channels": 1, "regions": [{"id": "r", "start": 5, "end": 5}]})) }
    error.path.should eq "/regions/0/end"
  end

  it "publishes document and operation schemas" do
    AE::EditDocument.document_schema["properties"]["edits"]["items"]["oneOf"].as_a.size.should be > 20
    names = AE::EditDocument.operations_schema["items"]["oneOf"].as_a.map(&.["properties"]["op"]["const"].as_s)
    names.should contain "set_loop"
    names.should contain "trim"
  end

  it "uses the registry it was given" do
    registry = AE::OpRegistry.standard
    registry.register("double", "Double the level", {} of String => JSON::Any) do |params|
      AE::Ops::Gain.new(AE::Params.new(JSON.parse(%({"db": 6.0206})), params.path)).as(AE::EditOp)
    end
    takes = MemoryTakes.new
    takes.buffers["a.flac"] = AE::SampleBuffer.silence(10, 1, 48_000).map { |chunk, _first| chunk.fill(0.25_f32) }
    doc = AE::EditDocument.blank(48_000, 1, takes.renderer, registry)
    doc.apply_json(ops(%([{"op": "add_take", "name": "a", "file": "a.flac"}, {"op": "insert_take", "take": "a"}, {"op": "double"}])))
    doc.render.peak.should be_close(0.5, 1e-4)
    expect_raises(AE::Error) { AE::EditDocument.blank.apply_json(ops(%([{"op": "double"}]))) }
  end
end
