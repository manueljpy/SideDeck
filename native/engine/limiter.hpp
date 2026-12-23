// Look-ahead peak limiter for one stereo pair.
#pragma once

#include <algorithm>
#include <array>
#include <cmath>

// Delays the audio by ~2 ms so the gain can come down smoothly before a peak
// instead of cutting its top off. Left and right share one gain, which keeps
// the stereo image still. Below the ceiling, samples pass through unchanged.
//
// The required gain is held at its minimum over the look-ahead, released
// exponentially, then averaged over the same length. Every value in that
// average is already low enough for the sample leaving the delay, so the
// output can't exceed the ceiling.
//
// Audio thread only. No allocation.
class Limiter {
public:
  static constexpr float kCeiling = 0.966f; // -0.3 dBFS
  static constexpr float kLookaheadSec = 0.002f;
  static constexpr float kReleaseSec = 0.1f;

  int latencyFrames() const { return n_ - 1; }

  void prepare(int sampleRate) {
    if (sampleRate == sampleRate_) {
      return;
    }
    sampleRate_ = sampleRate;
    n_ = std::max(2, std::min(kMaxFrames, (int)((float)sampleRate * kLookaheadSec)));
    release_ = 1.0f - std::exp(-1.0f / ((float)sampleRate * kReleaseSec));
    reset();
  }

  void reset() {
    left_.fill(0.0f);
    right_.fill(0.0f);
    average_.fill(1.0f);
    sum_ = (double)n_;
    envelope_ = 1.0f;
    pos_ = 0;
    head_ = 0;
    count_ = 0;
    time_ = 0;
  }

  void process(float& l, float& r) {
    const float peak = std::max(std::fabs(l), std::fabs(r));
    const float held = holdMin(peak > kCeiling ? kCeiling / peak : 1.0f);

    if (held <= envelope_) {
      envelope_ = held;
    } else {
      envelope_ += (held - envelope_) * release_;
      if (envelope_ > 0.9999f && held == 1.0f) {
        envelope_ = 1.0f;
      }
    }

    sum_ += (double)envelope_ - (double)average_[pos_];
    average_[pos_] = envelope_;
    const float gain = (float)(sum_ / (double)n_);

    left_[pos_] = l;
    right_[pos_] = r;
    pos_ = pos_ + 1 == n_ ? 0 : pos_ + 1;
    l = left_[pos_] * gain;
    r = right_[pos_] * gain;
  }

private:
  static constexpr int kMaxFrames = 512;

  // Minimum of the last n_ values: a queue kept in rising order, so the
  // smallest is always at the front.
  float holdMin(float v) {
    if (count_ > 0 && time_ - queueTime_[head_] >= (unsigned)n_) {
      head_ = (head_ + 1) % kMaxFrames;
      --count_;
    }
    while (count_ > 0 && queue_[(head_ + count_ - 1) % kMaxFrames] >= v) {
      --count_;
    }
    const int tail = (head_ + count_) % kMaxFrames;
    queue_[tail] = v;
    queueTime_[tail] = time_++;
    ++count_;
    return queue_[head_];
  }

  int sampleRate_ = 0;
  int n_ = 2;
  float release_ = 0.0f;
  float envelope_ = 1.0f;
  double sum_ = 2.0;
  int pos_ = 0;
  std::array<float, kMaxFrames> left_{}, right_{}, average_{};
  std::array<float, kMaxFrames> queue_{};
  std::array<unsigned, kMaxFrames> queueTime_{};
  unsigned time_ = 0;
  int head_ = 0;
  int count_ = 0;
};
