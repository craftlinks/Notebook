// Fullscreen 3-vertex analytic pointy-top even-r hexagonal grid renderer
// with integrated GPU hover kernel inspector (inner/outer rings) and brush footprint.

struct RenderParams {
    grid_width: u32,
    grid_height: u32,
    canvas_width: f32,
    canvas_height: f32,
    pan_x: f32,
    pan_y: f32,
    zoom: f32,
    border_width: f32,
    hover_col: i32,
    hover_row: i32,
    inner_min: i32,
    inner_max: i32,
    outer_min: i32,
    outer_max: i32,
    brush_radius: i32,
    overlay_flags: u32, // bit 0: kernel ring overlay, bit 1: brush footprint
};

@group(0) @binding(0) var<uniform> rp: RenderParams;
@group(0) @binding(1) var<storage, read> colors: array<vec4f>;

struct VSOut {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
};

@vertex
fn vs(@builtin(vertex_index) vi: u32) -> VSOut {
    var pos = array<vec2f, 3>(
        vec2f(-1.0, -1.0),
        vec2f(3.0, -1.0),
        vec2f(-1.0, 3.0),
    );
    var out: VSOut;
    let p = pos[vi];
    out.position = vec4f(p, 0.0, 1.0);
    out.uv = p * 0.5 + 0.5;
    return out;
}

const SQRT3: f32 = 1.7320508075688772;
const INV_SQRT3: f32 = 0.5773502691896257;
const HALF_SQRT3: f32 = 0.8660254037844386;

@fragment
fn fs(in: VSOut) -> @location(0) vec4f {
    let gw = f32(rp.grid_width);
    let gh = f32(rp.grid_height);

    let world_w = (gw + 0.5) * SQRT3;
    let world_h = gh * 1.5 + 0.5;

    let scale = max(world_w / max(rp.canvas_width, 1.0), world_h / max(rp.canvas_height, 1.0)) / max(rp.zoom, 0.05);

    let px_centered = (in.uv.x - 0.5) * rp.canvas_width;
    let py_centered = (in.uv.y - 0.5) * rp.canvas_height;

    let wx = px_centered * scale + world_w * 0.5 - rp.pan_x;
    let wy = py_centered * scale + world_h * 0.5 - rp.pan_y;

    let sx = wx - 0.5 * SQRT3;
    let sy = wy - 1.0;

    let qf = INV_SQRT3 * sx - (1.0 / 3.0) * sy;
    let rf = (2.0 / 3.0) * sy;
    let sf = -qf - rf;

    var rq = round(qf);
    var rr = round(rf);
    var rs = round(sf);

    let dq = abs(rq - qf);
    let dr = abs(rr - rf);
    let ds = abs(rs - sf);

    if (dq > dr && dq > ds) {
        rq = -rr - rs;
    } else if (dr > ds) {
        rr = -rq - rs;
    }

    let qi = i32(rq);
    let ri = i32(rr);

    let row = ri;
    let col = qi + ((ri + (ri & 1)) >> 1);

    if (col < 0 || col >= i32(rp.grid_width) || row < 0 || row >= i32(rp.grid_height)) {
        return vec4f(0.035, 0.04, 0.055, 1.0);
    }

    let idx = u32(row) * rp.grid_width + u32(col);
    var col_rgb = colors[idx].rgb;

    // Exact pointy-top hex SDF in [0, 1] (0 at center, 1 at edge)
    let cx = (rq + 0.5 * rr + 0.5) * SQRT3;
    let cy = rr * 1.5 + 1.0;
    let local = abs(vec2f(wx - cx, wy - cy));
    let hex_d = max(local.x, local.x * 0.5 + local.y * HALF_SQRT3) / HALF_SQRT3;

    // Optional subtle hex grid borders
    if (rp.border_width > 0.0001 && hex_d > 1.0 - rp.border_width) {
        col_rgb = mix(col_rgb, vec3f(0.11, 0.13, 0.18), 0.65);
    }

    // Hover kernel ring overlay (from LivingComputation) & interactive brush footprint
    if (rp.hover_col >= 0 && rp.overlay_flags != 0u) {
        let hq = rp.hover_col - ((rp.hover_row + (rp.hover_row & 1)) >> 1);
        let hr = rp.hover_row;
        let dqh = qi - hq;
        let drh = ri - hr;
        let hdist = max(abs(dqh), max(abs(drh), abs(dqh + drh)));

        // Kernel rings (bit 0)
        if ((rp.overlay_flags & 1u) != 0u) {
            if (hdist >= rp.inner_min && hdist <= rp.inner_max && rp.inner_max > 0) {
                let edge_boost = select(0.28, 0.72, hex_d > 0.80);
                col_rgb = mix(col_rgb, vec3f(0.16, 0.94, 0.56), edge_boost);
            } else if (hdist >= rp.outer_min && hdist <= rp.outer_max && rp.outer_max > 0) {
                let edge_boost = select(0.22, 0.64, hex_d > 0.80);
                col_rgb = mix(col_rgb, vec3f(1.0, 0.44, 0.26), edge_boost);
            }
        }

        // Brush footprint (bit 1)
        if ((rp.overlay_flags & 2u) != 0u && rp.brush_radius >= 0 && hdist <= rp.brush_radius) {
            let rim = select(0.14, 0.82, hex_d > 0.78);
            col_rgb = mix(col_rgb, vec3f(0.30, 0.86, 1.0), rim);
        }

        // Hovered center cell crisp white outline
        if (hdist == 0 && hex_d > 0.72) {
            col_rgb = mix(col_rgb, vec3f(1.0, 1.0, 1.0), 0.9);
        }
    }

    return vec4f(col_rgb, 1.0);
}
