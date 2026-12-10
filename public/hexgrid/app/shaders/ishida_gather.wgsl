// Zero-atomic streaming gather WebGPU compute shader for:
//   1. Ishida (2020) emergent biological morphogenesis on a hex grid (PR #2)
//   2. Mass-conserving hex token diffusion (refactored from 7c24486 atomic scatter)
//
// Reformulation benefits vs original CPU simulation.ts & atomic compute shader:
//   - Zero atomics and zero race conditions (each thread gathers from self + 6 neighbors)
//   - Streaming lower/total accumulators reduce memory from 25*2*4 = 200 B/cell to 16 B/cell (12.5x)
//   - Fixes residual-token neighbor bug, missing bin 11, parity(y) bug, and inner-loop fill(0)
//   - All 23 diffusion sub-steps execute in a single GPU command submission with zero CPU readback

struct IshidaParams {
    grid_width: u32,
    grid_height: u32,
    is_lower_half: u32,
    _pad: u32,
    residual_rate: f32,
    removal_threshold: f32,
    init_tokens: f32,
    morphogenesis: f32,
    fg_r: f32,
    fg_g: f32,
    fg_b: f32,
    _pad0: f32,
    glow_r: f32,
    glow_g: f32,
    glow_b: f32,
    _pad1: f32,
};

@group(0) @binding(0) var<uniform> ip: IshidaParams;
@group(0) @binding(1) var<storage, read> state_in: array<u32>;
@group(0) @binding(2) var<storage, read_write> state_out: array<u32>;
@group(0) @binding(3) var<storage, read> bin_in: array<f32>;
@group(0) @binding(4) var<storage, read_write> bin_out: array<f32>;
@group(0) @binding(5) var<storage, read_write> accum: array<vec2f>;
@group(0) @binding(6) var<storage, read_write> colors: array<vec4f>;

fn wrap_i32(v: i32, n: i32) -> i32 {
    let m = v % n;
    return select(m, m + n, m < 0);
}

fn wrap_index(x: i32, y: i32, w: i32, h: i32) -> u32 {
    return u32(wrap_i32(y, h)) * u32(w) + u32(wrap_i32(x, w));
}

// Pass 1: Seed bin_out (bin 0) from active cells and clear lower/total accumulators.
@compute @workgroup_size(16, 16)
fn init_step(@builtin(global_invocation_id) gid: vec3u) {
    if (gid.x >= ip.grid_width || gid.y >= ip.grid_height) {
        return;
    }
    let idx = gid.y * ip.grid_width + gid.x;
    let is_active = state_in[idx] > 0u;
    bin_out[idx] = select(0.0, ip.init_tokens, is_active);
    accum[idx] = vec2f(0.0, 0.0);
}

// Pass 2 (repeated B - 1 times, ping-ponging bin_in <-> bin_out):
//   - Keep residual fraction of bin_in[idx] (if >= removal_threshold) and fold into accum.
//   - Gather diffused fraction (1 - residual_rate) / 7 from self + 6 even-r hex neighbors into bin_out[idx].
@compute @workgroup_size(16, 16)
fn diffuse_step(@builtin(global_invocation_id) gid: vec3u) {
    if (gid.x >= ip.grid_width || gid.y >= ip.grid_height) {
        return;
    }
    let w = i32(ip.grid_width);
    let h = i32(ip.grid_height);
    let x = i32(gid.x);
    let y = i32(gid.y);
    let par = y & 1;
    let idx = gid.y * ip.grid_width + gid.x;

    let self_val = bin_in[idx];

    // Residual staying in current bin t
    var residual = self_val * ip.residual_rate;
    if (residual < ip.removal_threshold) {
        residual = 0.0;
    }

    var acc = accum[idx];
    acc.y = acc.y + residual;
    if (ip.is_lower_half != 0u) {
        acc.x = acc.x + residual;
    }
    accum[idx] = acc;

    // Exact 7-way gather (self + 6 hex neighbors) into bin t + 1
    let sum7 =
        self_val +
        bin_in[wrap_index(x - 1, y, w, h)] +
        bin_in[wrap_index(x + 1, y, w, h)] +
        bin_in[wrap_index(x - par, y + 1, w, h)] +
        bin_in[wrap_index(x + 1 - par, y + 1, w, h)] +
        bin_in[wrap_index(x - par, y - 1, w, h)] +
        bin_in[wrap_index(x + 1 - par, y - 1, w, h)];

    var diffused = sum7 * ((1.0 - ip.residual_rate) / 7.0);
    if (diffused < ip.removal_threshold) {
        diffused = 0.0;
    }
    bin_out[idx] = diffused;
}

// Pass 3: Fold final bin (B - 1), apply Ishida morphogenesis rule, and update render colors.
@compute @workgroup_size(16, 16)
fn transition_step(@builtin(global_invocation_id) gid: vec3u) {
    if (gid.x >= ip.grid_width || gid.y >= ip.grid_height) {
        return;
    }
    let idx = gid.y * ip.grid_width + gid.x;
    let last_bin = bin_in[idx];
    let acc = accum[idx];

    let lower_count = acc.x;
    let total_count = acc.y + last_bin;
    let threshold = total_count * ip.morphogenesis;

    let prev = state_in[idx];
    var next_s = prev;
    if (lower_count > threshold) {
        next_s = 1u;
    } else if (lower_count < threshold) {
        next_s = 0u;
    }
    state_out[idx] = next_s;

    // Render crisp active state with token-field aura for inactive cells
    if (next_s > 0u) {
        colors[idx] = vec4f(ip.fg_r, ip.fg_g, ip.fg_b, 1.0);
    } else {
        let glow = pow(clamp(total_count / max(ip.init_tokens * 0.55, 1.0), 0.0, 1.0), 0.85);
        colors[idx] = vec4f(glow * ip.glow_r, glow * ip.glow_g, glow * ip.glow_b, 1.0);
    }
}

// Standalone pure 6-neighbor hex token diffusion (clean gather version of 7c24486)
@compute @workgroup_size(16, 16)
fn pure_diffusion_step(@builtin(global_invocation_id) gid: vec3u) {
    if (gid.x >= ip.grid_width || gid.y >= ip.grid_height) {
        return;
    }
    let w = i32(ip.grid_width);
    let h = i32(ip.grid_height);
    let x = i32(gid.x);
    let y = i32(gid.y);
    let par = y & 1;
    let idx = gid.y * ip.grid_width + gid.x;

    // 7-way isotropic hex diffusion (conserves total token mass exactly)
    let next_val = (
        bin_in[idx] +
        bin_in[wrap_index(x - 1, y, w, h)] +
        bin_in[wrap_index(x + 1, y, w, h)] +
        bin_in[wrap_index(x - par, y + 1, w, h)] +
        bin_in[wrap_index(x + 1 - par, y + 1, w, h)] +
        bin_in[wrap_index(x - par, y - 1, w, h)] +
        bin_in[wrap_index(x + 1 - par, y - 1, w, h)]
    ) / 7.0;

    bin_out[idx] = next_val;
    let v = clamp(next_val / max(ip.init_tokens * 0.08, 1.0), 0.0, 1.0);
    colors[idx] = vec4f(v * 0.4, v * 0.85, min(v * 1.2, 1.0), 1.0);
}
