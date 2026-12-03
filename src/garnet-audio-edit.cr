require "json"
require "garnet-audio"

module Garnet::AudioEdit
  # Raised for invalid edit lists, operations and files. *code* is a stable
  # machine-readable tag (`invalid_op`, `unknown_take`, `out_of_range`,
  # `invalid_file`, `revision_conflict`, ...) and *path* points at the
  # offending JSON value when there is one.
  class Error < Garnet::Error
    getter code : String
    getter path : String?

    def initialize(message : String, @code : String = "invalid_value", @path : String? = nil)
      super(message)
    end
  end

  MAX_CHANNELS = 32

  def self.check_format(channels : Int32, sample_rate : Int32) : Nil
    raise ArgumentError.new("Channel count must be within 1 and #{MAX_CHANNELS}") unless 1 <= channels <= MAX_CHANNELS
    raise ArgumentError.new("Sample rate must be within 1000 and 768000 Hz") unless 1_000 <= sample_rate <= 768_000
  end

  # Converts decibels to a linear amplitude factor.
  def self.db_to_gain(db : Float64) : Float64
    10.0 ** (db / 20.0)
  end

  # Converts a linear amplitude to decibels (-infinity for 0).
  def self.gain_to_db(gain : Float64) : Float64
    gain <= 0.0 ? -Float64::INFINITY : 20.0 * ::Math.log10(gain)
  end
end

require "./garnet-audio-edit/block"
require "./garnet-audio-edit/sample_buffer"
require "./garnet-audio-edit/pyramid"
require "./garnet-audio-edit/curves"
require "./garnet-audio-edit/dsp/fft"
require "./garnet-audio-edit/dsp/resampler"
require "./garnet-audio-edit/dsp/wsola"
require "./garnet-audio-edit/dsp/channels"
require "./garnet-audio-edit/effects"
require "./garnet-audio-edit/loudness"
require "./garnet-audio-edit/analysis"
require "./garnet-audio-edit/spectrum"
require "./garnet-audio-edit/codec/md5"
require "./garnet-audio-edit/codec/bits"
require "./garnet-audio-edit/codec/wav"
require "./garnet-audio-edit/codec/flac_encoder"
require "./garnet-audio-edit/codec/flac_decoder"
require "./garnet-audio-edit/codec/files"
require "./garnet-audio-edit/ops"
require "./garnet-audio-edit/render"
require "./garnet-audio-edit/document"
