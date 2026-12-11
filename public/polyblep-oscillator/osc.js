// A JavaScript port of Thrum's oscillator (thrum/src/osc.zig, pitch.zig, drift.zig), for
// demonstration and teaching. It follows the Zig kernel operation for operation: the same integer
// phase, the same tables, the same residuals, the same order of floating-point operations. Where
// Zig computes in f32 the port rounds with Math.fround, and where Zig wraps a u32 the port uses
// `>>> 0`, so it renders the kernel's samples bit for bit (see check.mjs).
//
// thrumOscFactory() is self-contained on purpose: the page turns it into text with toString() to
// run the same code inside an AudioWorklet.

function thrumOscFactory() {
  'use strict';

  const f32 = Math.fround;

  // ---- Constants (osc.zig) ------------------------------------------------------------------

  const CYCLE = 4294967296; // 2^32: one cycle in phase units
  const HALF_CYCLE = 2147483648; // 2^31
  const QUARTER_CYCLE = 1073741824; // 2^30

  const FREQUENCY_MIN_HZ = 20;
  const FREQUENCY_MAX_HZ = 20000;
  const OCTAVES_MIN = -10;
  const OCTAVES_MAX = 10;
  const WIDTH_MIN = f32(0.05);
  const WIDTH_MAX = f32(0.95);
  const SHAPE_MAX = 4; // 0 sine, 1 triangle, 2 saw, 3 square, 4 noise
  const SHAPE_NAMES = ['sine', 'triangle', 'saw', 'square', 'noise'];

  // ---- Pitch (pitch.zig) --------------------------------------------------------------------

  // 2^(index / 1024) for one octave, and a guard entry of exactly 2, so index + 1 never wraps.
  const EXP2_SIZE = 1024;
  const EXP2_OFFSET_OCTAVES = 16;
  const exp2Table = new Float64Array(EXP2_SIZE + 1);
  for (let index = 0; index < EXP2_SIZE; index++) exp2Table[index] = Math.pow(2, index / EXP2_SIZE);
  exp2Table[EXP2_SIZE] = 2;

  // 2^octaves from the table: linear interpolation inside one octave, then a power of two.
  // Within 1e-7 relative, exact at whole octaves, exactly 1 at 0.
  function exp2(octaves) {
    const scaled = (f32(octaves) + EXP2_OFFSET_OCTAVES) * EXP2_SIZE;
    const whole = Math.trunc(scaled);
    const fraction = scaled - whole;
    const index = whole % EXP2_SIZE;
    const octave = Math.floor(whole / EXP2_SIZE) - EXP2_OFFSET_OCTAVES;
    const low = exp2Table[index];
    const high = exp2Table[index + 1];
    return (low + (high - low) * fraction) * Math.pow(2, octave);
  }

  function clamp(value, low, high) {
    return Math.min(Math.max(value, low), high);
  }

  // A sum of octave inputs held inside exp2's domain.
  function octavesClamp(octaves) {
    return clamp(f32(octaves), OCTAVES_MIN, OCTAVES_MAX);
  }

  // hz * 2^octaves, clamped to the range the caller names.
  function hzOf(hz, octaves, minHz, maxHz) {
    return clamp(f32(hz) * exp2(octaves), minHz, maxHz);
  }

  // The phase increment for `frequencyHz` raised by `pitchOctaves` at `rateHz`: the hertz times
  // 2^32 / rate, truncated. Thrum keeps 2^32 / rate in a table of three rates; any rate works here.
  function incrementAt(rateHz, frequencyHz, pitchOctaves) {
    const hz = hzOf(frequencyHz, pitchOctaves, FREQUENCY_MIN_HZ, FREQUENCY_MAX_HZ);
    return Math.trunc(hz * (CYCLE / rateHz));
  }

  function incrementOf(frequencyHz, pitchOctaves) {
    return incrementAt(48000, frequencyHz, pitchOctaves);
  }

  // The phase at which a square of `width` falls.
  function widthOf(width) {
    return Math.trunc(f32(width) * CYCLE);
  }

  // The phase offset for `cycles`: wrapped to one cycle, rounded to the nearest unit, half up.
  // 0.25 is a quarter cycle, -0.25 three quarters, every whole number 0.
  function offsetOf(cycles) {
    const value = f32(cycles);
    const fraction = value - Math.floor(value);
    return Math.trunc(fraction * CYCLE + 0.5) >>> 0;
  }

  // The phase a read moved over one sample, as the corrections take it: the increment plus the
  // change of offset, wrapping; its magnitude when the read went backwards; held between 1 and
  // just under half a cycle.
  function stepOf(increment, offsetLast, offset) {
    const forward = (increment + ((offset - offsetLast) >>> 0)) >>> 0;
    const distance = forward < HALF_CYCLE ? forward : (0 - forward) >>> 0;
    return clamp(distance, 1, HALF_CYCLE - 1);
  }

  // ---- Sine ---------------------------------------------------------------------------------

  // One cycle of a unit sine in 4096 entries, and a guard entry equal to the first.
  const SINE_SIZE = 4096;
  const FRACTION_BITS = 20; // the phase bits below the table index
  const FRACTION_MASK = (1 << FRACTION_BITS) - 1;
  const FRACTION_SCALE = 1 / (1 << FRACTION_BITS);
  const sineTable = new Float32Array(SINE_SIZE + 1);
  for (let index = 0; index < SINE_SIZE; index++) {
    sineTable[index] = Math.sin((2 * Math.PI * index) / SINE_SIZE);
  }
  sineTable[SINE_SIZE] = sineTable[0];

  // The unit sine at `phase`: the top 12 bits pick two entries, the low 20 interpolate.
  function sine(phase) {
    const index = phase >>> FRACTION_BITS;
    const fraction = f32((phase & FRACTION_MASK) * FRACTION_SCALE);
    const low = sineTable[index];
    const high = sineTable[index + 1];
    return f32(low + f32(f32(high - low) * fraction));
  }

  // ---- Band limiting ------------------------------------------------------------------------

  // What to add to a unit step at `x` samples from it, so it becomes the step smoothed by the
  // cubic B-spline: the 4-point polyBLEP. Odd in x, and 0 from two samples away.
  function residualStep(x) {
    if (x < -1) {
      const y = x + 2;
      return (y * y * y * y) / 24;
    }
    if (x < 0) return 0.5 + (4 * x - 2 * x * x * x - 0.75 * x * x * x * x) / 6;
    if (x < 1) return -0.5 + (4 * x - 2 * x * x * x + 0.75 * x * x * x * x) / 6;
    const y = 2 - x;
    return -(y * y * y * y) / 24;
  }

  // The integral of residualStep: what to add to a unit change of slope at `x` samples from it,
  // the polyBLAMP. Even in x, and 0 from two samples away.
  function residualRamp(x) {
    const a = Math.abs(x);
    if (a < 1) {
      const a2 = a * a;
      return 7 / 30 - a / 2 + (2 * a2 - 0.5 * a2 * a2 + 0.15 * a2 * a2 * a) / 6;
    }
    const y = 2 - a;
    return (y * y * y * y * y) / 120;
  }

  // The residual of the edge at phase `edge` for the sample at `phase`: from its last crossing
  // and its next one, whichever lie within two samples. `since` is an exact integer distance, so
  // whether a sample is near an edge costs two comparisons, and the division runs only near one.
  function correction(residual, phase, increment, edge) {
    const reach = 2 * increment;
    const since = (phase - edge) >>> 0;
    const until = CYCLE - since;
    let result = 0;
    if (since < reach) result += residual(since / increment);
    if (until < reach) result += residual(-until / increment);
    return result;
  }

  // ---- The shapes, each 0 at phase 0 and rising with the sine --------------------------------

  // A rising saw with its edge from +1 to -1 at the half cycle.
  function saw(phase, increment) {
    const naive = ((phase + HALF_CYCLE) >>> 0) / HALF_CYCLE - 1;
    return naive - 2 * correction(residualStep, phase, increment, HALF_CYCLE);
  }

  // +1 up to `width`, -1 after: a rising edge at 0 and a falling one at `width`.
  function square(phase, increment, width) {
    const naive = phase < width ? 1 : -1;
    const rise = correction(residualStep, phase, increment, 0);
    const fall = correction(residualStep, phase, increment, width);
    return naive + 2 * rise - 2 * fall;
  }

  // +1 at a quarter cycle, -1 at three quarters; the slope changes by 8 a cycle at each corner.
  function triangle(phase, increment) {
    const shifted = ((phase + QUARTER_CYCLE) >>> 0) / CYCLE;
    const naive = 1 - 4 * Math.abs(shifted - 0.5);
    const slopeChange = (8 * increment) / CYCLE;
    const top = correction(residualRamp, phase, increment, QUARTER_CYCLE);
    const bottom = correction(residualRamp, phase, increment, 3 * QUARTER_CYCLE);
    return naive + slopeChange * (bottom - top);
  }

  // ---- Noise --------------------------------------------------------------------------------

  // Chris Wellons's lowbias32, a bijection on u32 with low bias.
  function hash(value) {
    let x = value >>> 0;
    x ^= x >>> 16;
    x = Math.imul(x, 0x7feb352d);
    x ^= x >>> 15;
    x = Math.imul(x, 0x846ca68b);
    x ^= x >>> 16;
    return x >>> 0;
  }

  // Uniform in [-1, 1) from the top 24 bits of the hash, so every value is exact in f32. A sample
  // depends only on the seed and the frame, never on what was played before it.
  function noise(frame, seed) {
    const bits = hash((frame ^ seed) >>> 0) >>> 8;
    return bits * (1 / 8388608) - 1;
  }

  // ---- The kernel ---------------------------------------------------------------------------

  // One waveform read at `phase`, with the corrections at `step`.
  function wave(oscillator, shape, phase, step) {
    switch (shape) {
      case 0:
        return sine(phase);
      case 1:
        return f32(triangle(phase, step));
      case 2:
        return f32(saw(phase, step));
      case 3:
        return f32(square(phase, step, oscillator.width));
      default:
        return noise(oscillator.frame, oscillator.seed);
    }
  }

  // The blend of the shapes either side of `shape`, read at `phase`: a whole number computes one
  // waveform, a fraction crossfades the two neighbours.
  function blend(oscillator, shape, phase, step) {
    const value = f32(shape);
    const index = Math.trunc(value);
    const fraction = f32(value - index);
    let result = wave(oscillator, index, phase, step);
    if (fraction > 0) {
      const upper = wave(oscillator, index + 1, phase, step);
      result = f32(result + f32(f32(upper - result) * fraction));
    }
    return result;
  }

  // Six 32-bit words: the whole state of one oscillator.
  class Oscillator {
    constructor(options) {
      this.phase = 0; // the point in the cycle; wraps once per cycle
      this.increment = options.increment; // added to the phase each sample; below 2^31
      this.width = options.width; // the phase at which the square falls
      this.frame = 0; // samples since init, for the noise; wraps
      this.seed = hash(options.seed); // mixed, so nearby seeds give unrelated noise
      this.offset = 0; // the offset the last sample was read at
    }

    tune(increment) {
      this.increment = increment;
    }

    // The sample at the current phase, then one sample on.
    next(shape) {
      const value = blend(this, shape, this.phase, this.increment);
      this.phase = (this.phase + this.increment) >>> 0;
      this.frame = (this.frame + 1) >>> 0;
      return value;
    }

    // The sample at the current phase moved by `offset` (from offsetOf): phase modulation. The
    // accumulator advances by the increment alone, so the offset never accumulates, and the
    // corrections use the step the read actually took.
    nextAt(shape, offset) {
      const step = stepOf(this.increment, this.offset, offset);
      const value = blend(this, shape, (this.phase + offset) >>> 0, step);
      this.offset = offset;
      this.phase = (this.phase + this.increment) >>> 0;
      this.frame = (this.frame + 1) >>> 0;
      return value;
    }
  }

  // ---- Drift (drift.zig) --------------------------------------------------------------------

  // SplitMix64: the state advances by the golden ratio in 64 bits, then a fixed mix.
  const GAMMA = 0x9e3779b97f4a7c15n;
  const MASK64 = 0xffffffffffffffffn;
  const STEP_FRAMES = 64; // the curve is computed once per 64 frames: 750 steps a second
  const STEPS_PER_SECOND = 750;
  const DRIFT_MAX_OCTAVES = f32(1 / 24); // 50 cents either way
  const DRIFT_SEGMENT_STEPS = 2250; // the osc module's segments: 3 s

  function draw(state) {
    state.generator = (state.generator + GAMMA) & MASK64;
    let z = state.generator;
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & MASK64;
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & MASK64;
    return z ^ (z >> 31n);
  }

  // A target in [-1, 1) from a draw's top 24 bits.
  function targetOf(bits) {
    return Number(bits >> 40n) * (1 / 8388608) - 1;
  }

  // The curve at `step` of a segment of `steps`, from `from` to `to` by smoothstep.
  function glideOf(from, to, step, steps) {
    const progress = step / steps;
    const smooth = progress * progress * (3 - 2 * progress);
    return f32(from + (to - from) * smooth);
  }

  // A curve in [-1, 1] that wanders and never repeats in a run. It starts at 0 and glides to the
  // first draw, so a new note starts in tune.
  class Drift {
    constructor(seed) {
      this.generator = BigInt(seed >>> 0);
      this.from = 0;
      this.to = targetOf(draw(this));
      this.value = 0; // held for the current step
      this.step = 0; // steps into the segment
      this.steps = DRIFT_SEGMENT_STEPS;
      this.frame = 0; // frames into the step
    }

    // The curve for this frame, then one frame on.
    next(stepFrames) {
      if (this.frame === 0) this.value = glideOf(this.from, this.to, this.step, this.steps);
      const result = this.value;
      this.frame += 1;
      if (this.frame === stepFrames) {
        this.frame = 0;
        this.step += 1;
        if (this.step === this.steps) {
          this.step = 0;
          this.from = this.to;
          this.to = targetOf(draw(this));
        }
      }
      return result;
    }
  }

  // ---- The module (modules/oscillator.zig), one lane -----------------------------------------

  // The kernel behind its six parameters. Each frame it sums the octave inputs, re-tunes only if
  // the hertz or the octaves changed, and reads the kernel plainly or at a phase offset.
  class OscModule {
    constructor(rateHz, seed) {
      this.rateHz = rateHz;
      this.kernel = new Oscillator({
        increment: incrementAt(rateHz, 440, 0),
        width: widthOf(0.5),
        seed,
      });
      this.drift = new Drift(seed);
      this.stepFrames = Math.round((STEP_FRAMES * rateHz) / 48000);
      this.hzFor = NaN; // the inputs the increment was computed for
      this.octavesFor = NaN;
      this.widthFor = NaN;
    }

    // One sample. `p` holds the knobs: frequency (Hz), pitch (octaves), shape (0 to 4), width,
    // phase (cycles), drift (octaves, 0 to 1/24). `phaseMod` is a cable into `phase`, in cycles.
    next(p, phaseMod) {
      const curve = this.drift.next(this.stepFrames);
      const sum = f32(p.pitch);
      const octaves = octavesClamp(p.drift === 0 ? sum : f32(sum + f32(f32(p.drift) * curve)));
      const hz = f32(p.frequency);
      if (hz !== this.hzFor || octaves !== this.octavesFor) {
        this.kernel.tune(incrementAt(this.rateHz, hz, octaves));
        this.hzFor = hz;
        this.octavesFor = octaves;
      }
      const width = clamp(f32(p.width), WIDTH_MIN, WIDTH_MAX);
      if (width !== this.widthFor) {
        this.kernel.width = widthOf(width);
        this.widthFor = width;
      }
      const shape = clamp(p.shape, 0, SHAPE_MAX);
      const phase = clamp(f32(f32(p.phase) + f32(phaseMod)), -4, 4);
      if (phase === 0 && this.kernel.offset === 0) return this.kernel.next(shape);
      return this.kernel.nextAt(shape, offsetOf(phase));
    }
  }

  return {
    CYCLE,
    HALF_CYCLE,
    QUARTER_CYCLE,
    FREQUENCY_MIN_HZ,
    FREQUENCY_MAX_HZ,
    WIDTH_MIN,
    WIDTH_MAX,
    SHAPE_MAX,
    SHAPE_NAMES,
    STEPS_PER_SECOND,
    DRIFT_MAX_OCTAVES,
    DRIFT_SEGMENT_STEPS,
    exp2,
    octavesClamp,
    hzOf,
    incrementAt,
    incrementOf,
    widthOf,
    offsetOf,
    stepOf,
    sine,
    residualStep,
    residualRamp,
    correction,
    saw,
    square,
    triangle,
    hash,
    noise,
    Oscillator,
    Drift,
    OscModule,
  };
}

// Measurement, not synthesis: a radix-2 FFT, the aliasing measure of thrum/src/aliasing.zig, the
// naive waveforms it compares against, and Bessel functions for the phase-modulation figure.
function thrumAnalysisFactory() {
  'use strict';

  const WINDOW_FRAMES = 8192;

  // An in-place iterative FFT; `re` and `im` are Float64Arrays of a power-of-two length.
  function fft(re, im) {
    const size = re.length;
    for (let i = 1, j = 0; i < size; i++) {
      let bit = size >> 1;
      for (; j & bit; bit >>= 1) j ^= bit;
      j ^= bit;
      if (i < j) {
        let t = re[i];
        re[i] = re[j];
        re[j] = t;
        t = im[i];
        im[i] = im[j];
        im[j] = t;
      }
    }
    for (let length = 2; length <= size; length <<= 1) {
      const angle = (-2 * Math.PI) / length;
      const half = length >> 1;
      for (let k = 0; k < half; k++) {
        const wr = Math.cos(angle * k);
        const wi = Math.sin(angle * k);
        for (let start = 0; start < size; start += length) {
          const a = start + k;
          const b = a + half;
          const tr = re[b] * wr - im[b] * wi;
          const ti = re[b] * wi + im[b] * wr;
          re[b] = re[a] - tr;
          im[b] = im[a] - ti;
          re[a] += tr;
          im[a] += ti;
        }
      }
    }
  }

  // The mean square each bin from 0 to size / 2 holds, so a sine of amplitude A exactly on a bin
  // reads A^2 / 2 there and the bins sum to the signal's mean square.
  function powerSpectrum(samples) {
    const size = samples.length;
    const re = Float64Array.from(samples);
    const im = new Float64Array(size);
    fft(re, im);
    const half = size / 2;
    const power = new Float64Array(half + 1);
    for (let k = 0; k <= half; k++) {
      const value = (re[k] * re[k] + im[k] * im[k]) / (size * size);
      power[k] = k === 0 || k === half ? value : 2 * value;
    }
    return power;
  }

  function decibels(ratio) {
    return 10 * Math.log10(Math.max(ratio, 1e-30));
  }

  // What folded in a window holding exactly `cycles` cycles, an odd number: every harmonic lands
  // on a multiple of `cycles`, and a folded partial never does, so every other bin is aliasing.
  function measure(samples, cycles) {
    const power = powerSpectrum(samples);
    let harmonic = 0;
    let folded = 0;
    let foldedMax = 0;
    for (let index = 1; index < power.length; index++) {
      if (index % cycles === 0) harmonic += power[index];
      else {
        folded += power[index];
        foldedMax = Math.max(foldedMax, power[index]);
      }
    }
    return {
      power,
      foldedDbc: decibels(foldedMax / power[cycles]),
      foldedTotalDb: decibels(folded / harmonic),
    };
  }

  // The same shapes at the same phases with no correction: what aliasing is measured against.
  function naiveAt(shape, phase, width) {
    const turns = phase / 4294967296;
    if (shape === 1) return 1 - 4 * Math.abs(((turns + 0.25) % 1) - 0.5);
    if (shape === 2) return 2 * ((turns + 0.5) % 1) - 1;
    return phase < width ? 1 : -1;
  }

  function naiveRender(shape, increment, width, out) {
    let phase = 0;
    for (let index = 0; index < out.length; index++) {
      out[index] = Math.fround(naiveAt(shape, phase, width));
      phase = (phase + increment) >>> 0;
    }
  }

  // J_order(x) for a whole order, by its integral: (1/pi) * integral of cos(order t - x sin t).
  function bessel(order, x) {
    const steps = 2000;
    let sum = 0;
    for (let i = 0; i < steps; i++) {
      const t = (Math.PI * (i + 0.5)) / steps;
      sum += Math.cos(order * t - x * Math.sin(t));
    }
    return sum / steps;
  }

  return { WINDOW_FRAMES, fft, powerSpectrum, decibels, measure, naiveAt, naiveRender, bessel };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { thrumOscFactory, thrumAnalysisFactory };
}
