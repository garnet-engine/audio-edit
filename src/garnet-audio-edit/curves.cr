module Garnet::AudioEdit
  # Fade shapes. `#gain` maps progress `t` in [0, 1] of a fade-in to a gain
  # in [0, 1]; a fade-out uses `gain(1 - t)`.
  enum FadeCurve
    # Straight line; a linear crossfade dips about 6 dB in the middle.
    Linear
    # `t²`: slow start, fast finish. Sounds natural for fade-outs of tails.
    Exponential
    # `1 - (1 - t)²`: fast start, slow finish.
    Logarithmic
    # Raised cosine `(1 - cos(πt)) / 2`: smooth at both ends.
    SCurve
    # `sin(πt / 2)`: constant power when paired with its mirror, the
    # default for crossfades between uncorrelated material.
    EqualPower

    def gain(t : Float64) : Float64
      t = t.clamp(0.0, 1.0)
      case self
      in .linear?      then t
      in .exponential? then t * t
      in .logarithmic? then 1.0 - (1.0 - t) * (1.0 - t)
      in .s_curve?     then 0.5 - 0.5 * ::Math.cos(::Math::PI * t)
      in .equal_power? then ::Math.sin(0.5 * ::Math::PI * t)
      end
    end

    # The JSON name (`"linear"`, `"s_curve"`, ...).
    def json_name : String
      to_s.underscore
    end

    def self.from_json_name(name : String) : FadeCurve
      values.find { |curve| curve.json_name == name } ||
        raise Error.new("Unknown fade curve #{name.inspect} (expected #{values.map(&.json_name).join(", ")})", "invalid_value")
    end
  end
end
