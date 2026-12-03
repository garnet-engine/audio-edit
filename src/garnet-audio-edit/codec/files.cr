module Garnet::AudioEdit
  # Loading and saving audio files.
  module AudioFile
    # Decodes *data*, recognized by its header: FLAC and WAV keep their own
    # rate, channel count and exact samples; anything else (MP3) goes
    # through `Audio::Sound.decode` and arrives as stereo at
    # *fallback_rate*.
    def self.decode(data : Bytes, fallback_rate : Int32 = Audio::SAMPLE_RATE) : SampleBuffer
      if data.size >= 4 && String.new(data[0, 4]) == "fLaC"
        Flac.decode(data).to_buffer
      elsif data.size >= 12 && String.new(data[0, 4]) == "RIFF"
        Wav.decode(data)
      else
        begin
          sound = Audio::Sound.decode(data, fallback_rate, Int32::MAX // 2)
        rescue ex : Audio::Error | ArgumentError
          raise Error.new("Could not decode audio: #{ex.message}", "invalid_file")
        end
        frames = sound.frames
        samples = Slice(Float32).new(frames * 2)
        # A unity-gain, center-panned voice on a fresh mixer copies the
        # sound's samples out unchanged.
        mixer = Audio::Mixer.new(fallback_rate)
        mixer.play(sound)
        mixer.render(samples)
        SampleBuffer.from_interleaved(samples, 2, fallback_rate)
      end
    end

    def self.load(path : String | Path, fallback_rate : Int32 = Audio::SAMPLE_RATE) : SampleBuffer
      decode(File.read(path).to_slice, fallback_rate)
    rescue ex : File::Error
      raise Error.new("Could not read #{path}: #{ex.message}", "invalid_file")
    end

    # Encodes *buffer* for *path*'s extension: `.flac` (FLAC at *bits*, 8 to
    # 24) or `.wav` (*format*).
    def self.encode(path : String | Path, buffer : SampleBuffer, bits : Int32 = 24,
                    format : SampleFormat = SampleFormat::Int24) : Bytes
      case Path[path].extension.downcase
      when ".flac" then Flac.encode(buffer, bits)
      when ".wav"  then Wav.encode(buffer, format)
      else              raise Error.new("Unsupported output extension for #{path} (use .flac or .wav)", "invalid_value")
      end
    end

    # Encodes and writes *buffer* atomically (see `.write_atomic`).
    def self.save(path : String | Path, buffer : SampleBuffer, bits : Int32 = 24,
                  format : SampleFormat = SampleFormat::Int24) : Nil
      write_atomic(path, encode(path, buffer, bits, format))
    end

    # Writes *data* to a temporary file next to *path*, then renames it into
    # place, so readers never see a partial file.
    def self.write_atomic(path : String | Path, data : Bytes | String) : Nil
      write_all_atomic({path.to_s => data})
    end

    # Writes several files so each appears complete: every temporary file
    # is written first, then all are renamed. A failure while writing
    # leaves the originals untouched.
    def self.write_all_atomic(files : Hash(String, Bytes | String)) : Nil
      temps = {} of String => String
      begin
        files.each do |path, data|
          Dir.mkdir_p(File.dirname(path))
          temp = "#{path}.tmp-#{Process.pid}-#{Random::Secure.hex(4)}"
          File.open(temp, "wb") do |file|
            data.is_a?(String) ? file.print(data) : file.write(data)
          end
          temps[path] = temp
        end
        temps.each { |path, temp| File.rename(temp, path) }
      rescue ex
        temps.each_value { |temp| File.delete?(temp) }
        raise ex
      end
    end
  end
end
