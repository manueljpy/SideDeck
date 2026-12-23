// Click-free control changes: gliding values and a filter that can be swept.
#pragma once

#include <algorithm>
#include <cmath>

// Controls are re-read this often, whatever the callback size.
constexpr int kGlideBlock = 32;
constexpr float kGlideSec = 0.005f;

// Moves a control toward its target over ~15 ms instead of jumping there.
struct Glide {
  float value = 0.0f;

  void snap(float target) { value = target; }

  // Advances by n frames. The caller ramps from the old value to the new one.
  float advance(float target, int n, float sampleRate) {
    const float from = value;
    value += (target - value) * ((float)n / ((float)n + kGlideSec * sampleRate));
    if (std::fabs(target - value) < 1.0e-4f) {
      value = target;
    }
    return from;
  }
};

// One-knob DJ filter, -1 high-pass .. 0 off .. +1 low-pass, 12 dB/oct
// Butterworth. State-variable form (Zavalishin / Simper): same response as the
// usual biquad, but it stays clean while the cutoff moves.
//
// Turning on, off, or from one side to the other fades through the dry signal,
// so the filter only ever starts or stops while it can't be heard.
class SweepFilter {
public:
  static constexpr float kDeadZone = 0.02f;
  static constexpr float kMinHz = 13.0f;
  static constexpr float kMaxHz = 22050.0f;

  void clearState() {
    l_ = {};
    r_ = {};
  }

  // For a deck that can't be heard: go straight to the target.
  void snap(float target) {
    side_ = sideOf(target);
    amount_.snap(side_ == 0 ? 0.0f : target);
    wet_ = side_ == 0 ? 0.0f : 1.0f;
    clearState();
  }

  void process(float* left, float* right, int n, float target, float sampleRate) {
    const int want = sideOf(target);
    if (side_ != want && wet_ <= 0.0f) {
      side_ = want;
      amount_.snap((float)want * kDeadZone);
      clearState();
    }
    if (side_ == 0) {
      return;
    }
    const bool leaving = side_ != want;
    amount_.advance(leaving ? (float)side_ * kDeadZone : target, n, sampleRate);
    setCutoff(sampleRate);

    const float step = (leaving ? -1.0f : 1.0f) / (kGlideSec * sampleRate);
    for (int i = 0; i < n; ++i) {
      wet_ = std::max(0.0f, std::min(1.0f, wet_ + step));
      left[i] += (run(l_, left[i]) - left[i]) * wet_;
      right[i] += (run(r_, right[i]) - right[i]) * wet_;
    }
  }

private:
  struct State {
    float ic1 = 0.0f, ic2 = 0.0f;
  };

  static int sideOf(float amount) {
    return amount > kDeadZone ? 1 : (amount < -kDeadZone ? -1 : 0);
  }

  void setCutoff(float sampleRate) {
    const float t =
        std::max(0.0f, (std::fabs(amount_.value) - kDeadZone) / (1.0f - kDeadZone));
    const float maxHz = std::min(kMaxHz, std::max(100.0f, sampleRate * 0.45f));
    const float hz = side_ > 0 ? maxHz * std::pow(kMinHz / maxHz, t)
                               : kMinHz * std::pow(maxHz / kMinHz, t);
    const float g = std::tan(3.14159265358979323846f * hz / sampleRate);
    a1_ = 1.0f / (1.0f + g * (g + kDamping));
    a2_ = g * a1_;
    a3_ = g * a2_;
  }

  float run(State& s, float x) const {
    const float v3 = x - s.ic2;
    const float v1 = a1_ * s.ic1 + a2_ * v3;
    const float v2 = s.ic2 + a2_ * s.ic1 + a3_ * v3;
    s.ic1 = 2.0f * v1 - s.ic1;
    s.ic2 = 2.0f * v2 - s.ic2;
    return side_ > 0 ? v2 : x - kDamping * v1 - v2;
  }

  static constexpr float kDamping = 1.41421356f; // 1/Q, Butterworth
  Glide amount_;
  int side_ = 0;
  float wet_ = 0.0f;
  float a1_ = 1.0f, a2_ = 0.0f, a3_ = 0.0f;
  State l_, r_;
};
