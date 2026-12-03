# garnet-audio-edit

Headless audio editing for Garnet. It is the sample-editing core that the
editor's Sound Lab, Music and voice-over work (Narrative, Localization)
build on. This shard has no UI; `garnet-ui-waveform` draws it.

- **Copy-on-write sample blocks.** A `SampleBuffer` is an immutable list of
  `Block`s of up to 4,096 interleaved Float32 frames, with any channel
  count. Each edit returns a new buffer that shares every block it didn't
  touch, so keeping the old buffer is an exact, cheap undo.
- **Non-destructive edit lists.** An `EditDocument` holds source takes
  (lossless FLAC side files) and an ordered list of typed JSON ops, and it
  renders them deterministically. It follows the
  `SceneData::AssetDocument` contract: atomic `apply_json` that returns
  inverse ops, a revision, validation with error codes and paths, and
  undo/redo.
- **Offline effects** through one `AudioEffect` interface that also runs on
  a live `Audio::Mixer` bus (`LiveEffect`). It reuses the `audio` shard's
  biquads, compressor, limiter, delay and reverb.
- **Analysis:** a peak/RMS pyramid for drawing, EBU R128 loudness and true
  peak, an STFT spectrogram, silence detection, onset detection and
  zero-crossing search.
- **Encoding:** a pure-Crystal FLAC encoder and decoder, and a WAV writer
  and reader.

```yaml
dependencies:
  garnet-audio-edit:
    github: garnet-engine/audio-edit
    branch: main
```

## Edit documents

```crystal
require "garnet-audio-edit"
alias AE = Garnet::AudioEdit

doc = AE::EditDocument.blank(sample_rate: 48_000, channels: 1,
  renderer: AE::Renderer.new("assets/sfx/door"))
add = doc.write_take("take3", recorded) # writes takes/take3.flac atomically
doc.apply_json([add] + JSON.parse(<<-OPS).as_a)
  [{"op": "insert_take", "take": "take3"},
   {"op": "trim", "start": 12800, "end": 43200},
   {"op": "fade_out", "length": 4800, "curve": "exponential"},
   {"op": "normalize", "lufs": -16},
   {"op": "set_loop", "start": 2400, "end": 28800, "snap": true}]
  OPS
buffer = doc.render           # SampleBuffer, cached per revision
doc.save("assets/sfx/door/door.sound.json")
```

The file format is `garnet-audio-edit-v1`:

```json
{
  "format": "garnet-audio-edit-v1",
  "sample_rate": 48000, "channels": 1,
  "takes": {"take3": {"file": "takes/take3.flac"}},
  "edits": [{"op": "insert_take", "take": "take3"}, {"op": "trim", "start": 12800, "end": 43200}],
  "markers": [{"id": "hit", "frame": 210}],
  "regions": [{"id": "body", "start": 0, "end": 9600, "name": "Body"}],
  "loop": {"start": 2400, "end": 28800}
}
```

Rendering starts from an empty buffer at the document's rate and channel
count, then applies each op in order. Frame positions in an op refer to the
buffer as it is when that op runs. The `Renderer` caches decoded takes and
the buffer after every op prefix. Appending an op re-runs only that op,
changing op `i` re-runs from `i`, and undoing an append is a cache hit.

### Edit ops

Ops that take `start`/`end` default to the whole buffer.

| Op | Fields | Effect |
| --- | --- | --- |
| `insert_take` | `take`, `at?`, `source_start?`, `length?`, `gain_db?` | Inserts (part of) a take, converted to the buffer's rate and channels |
| `insert_silence` | `at`, `length` | Inserts silence |
| `delete`, `trim` | `start?`, `end?` | Removes a range, or keeps only that range (crop) |
| `cut`, `copy`, `paste` | range / `at`, `overwrite?` | Clipboard within the edit list |
| `silence`, `invert`, `reverse` | range | Zero, flip polarity, reverse |
| `gain` | `db`, range | Level change |
| `normalize` | `peak_db` (with `true_peak?`) or `lufs`, range | Peak (dBFS or dBTP) or integrated-loudness target |
| `fade_in`, `fade_out` | `length`, `start?`/`end?`, `curve?` | `linear`, `exponential`, `logarithmic`, `s_curve` or `equal_power` |
| `crossfade` | `start`, `end`, `length`, `curve?` | Removes a range with a crossfade across the join |
| `resample` | `rate`, `quality?` | Windowed-sinc rate conversion (`fast`, `good`, `best`) |
| `varispeed` | `semitones`, range | Tape-style: pitch and duration change together |
| `convert_channels` | `channels`, `matrix?` | Downmix, upmix or an explicit gain matrix |
| `time_stretch` | `ratio`, range | Duration change keeping pitch (WSOLA) |
| `pitch_shift` | `semitones`, range | Pitch change keeping duration (WSOLA, then resampling) |
| `effects` | `chain`, range, `tail?` | Offline effect chain; `tail` lets reverb and delay ring out at the end |
| `dc_remove` | range | Subtracts each channel's mean |
| `noise_gate` | `threshold_db`, `attack_ms`, `hold_ms`, `release_ms`, `floor_db`, range | Downward gate |
| `trim_silence` | `threshold_db?`, `pad_ms?` | Trims quiet audio from both ends |

### Document operations

`apply_json` accepts any edit op, which appends it to `edits`, plus:
`insert_edit`, `set_edit`, `remove_edit`, `move_edit`, `add_take`,
`set_take`, `remove_take`, `add_marker`, `set_marker`, `remove_marker`,
`add_region`, `set_region`, `remove_region`, `set_loop`, `clear_loop` and
`set_format`. Each batch is atomic: the document is validated and rendered
before it commits. Each batch returns its exact inverse. Marker, region and
loop positions accept `"snap": true`, which moves them to the nearest zero
crossing (within 10 ms) of the current render before they are stored.

Markers, regions and loop points are positions in the rendered output. Edit
ops don't move them, so a mode that cuts audio before a marker updates the
marker in the same batch.

`EditDocument.document_schema` and `.operations_schema` return JSON
Schemas. To register `sound_edit` as an asset kind, an editor mode wraps
`EditDocument` in an `AssetDocument` subclass by forwarding `kind`,
`revision`, `tree`, `apply_json`, `validate`, `undo`, `redo` and
`metadata`.

## No global state

Registries are objects. `OpRegistry.standard` and
`EffectRegistry.standard` each build a new registry with the built-ins.
Every document holds its own registry, passed in or created fresh, and a
plugin registers into the registry it was handed. Two editing sessions in
one process never share a table.

## Effects (`AudioEffect`)

```crystal
effects = AE::EffectRegistry.standard
chain = effects.chain(JSON.parse(%([{"type": "highpass", "cutoff_hz": 80},
                                    {"type": "limiter", "ceiling_db": -1}])))
processed = chain.render(buffer, tail: true)

# The same effect, live on a mixer bus:
mixer.add_effect(mixer.master, AE::LiveEffect.new(effects.create(json)))
```

An `AudioEffect` processes interleaved Float32 with any channel count,
streaming and deterministically. It also exposes its parameters as JSON
and reports a `tail_seconds`. Built-in types: `lowpass`, `highpass`,
`bandpass`, `notch`, `peaking`, `lowshelf`, `highshelf`, `eq` (a list of
bands), `compressor`, `limiter`, `delay`, `reverb`, `gain`, `dc_blocker`
and `noise_gate`. The biquads, dynamics, delay and reverb are the `audio`
shard's `Audio::Effect`s. `StereoDspEffect` runs one instance per channel
pair. `EffectRegistry#schema` describes every type's parameters. This is
the "AudioEffect plugin kind" from the editor-modes plan: a mode registers
plugin effects into its registry.

## Analysis

- `PeakPyramid.new(buffer).columns(channel, start, frames_per_column, count)`
  returns exact min, max and RMS per column at any zoom. Each block keeps
  its own segment tree over 64-frame buckets, built once and shared by
  every buffer that shares the block. The pyramid adds a tree over blocks,
  so a column costs O(log n) whatever the zoom.
- `Loudness.measure(buffer)` returns BS.1770-4 / EBU R128 integrated,
  momentary-max and short-term-max loudness, loudness range (Tech 3342),
  sample peak, and true peak (4× oversampled). The specs check it against
  the EBU Tech 3341 and 3342 reference signals.
- `Spectrogram.compute(buffer, start, count, fft_size:, hop:)` returns a
  Hann-windowed STFT in dBFS.
- `Analysis.silences`, `.audible_range`, `.onsets` (spectral flux with an
  adaptive threshold), `.nearest_zero_crossing` and `.channel_stats`.

## Files

- `Flac.encode(buffer, bits)` / `Flac.decode(bytes)`. The encoder chooses
  per block between independent, left/side, right/side and mid/side coding,
  and per subframe between constant, verbatim, fixed predictors (orders 0
  to 4) and quantized LPC. It uses partitioned Rice coding chosen by exact
  bit counts, shifts out wasted bits, and writes STREAMINFO with an MD5, so
  `flac -t` verifies its output. The decoder handles the whole format and
  checks CRCs and the MD5. Integer samples round-trip bit-exactly, and the
  specs also decode through the `audio` shard's dr_flac and compare.
- `Wav.encode` / `Wav.decode` handle 16-, 24- and 32-bit integer and
  32-bit float PCM, using `WAVE_FORMAT_EXTENSIBLE` for more than two
  channels or more than 16 bits.
- `AudioFile.load` / `.save` / `.write_atomic` pick the format by header or
  extension. Saves write a temporary file and then rename it. MP3 loads
  through `Audio::Sound.decode`.

## Quality notes

- **Resampling** uses Kaiser-windowed sinc with a tabulated kernel.
  Stopband attenuation is about 60 dB (`fast`), 90 dB (`good`) or 100 dB
  (`best`).
- **Time stretch and pitch shift** use WSOLA: 40 ms grains with ±10 ms
  similarity search. It is clean on speech, single voices and sustained
  tones between about 0.5× and 2×. Transients can double or soften,
  polyphonic material can warble slightly, and very low notes can lose
  coherence. A phase vocoder with transient handling can replace it later
  behind the same ops.
- **Determinism:** the same document and takes always render to the same
  `SampleBuffer#checksum`. Ops built only on IEEE arithmetic (cuts, pastes,
  reverses, linear fades) produce identical checksums on every platform;
  the specs pin one. Ops that call `libm` (gain in dB, sines in kernels)
  are deterministic per platform.
- Buffers hold up to `Int32::MAX` frames (about 12 hours at 48 kHz) in
  memory. Streaming hour-long sessions from disk is not built yet.

## Development

```sh
shards install
crystal spec
```
