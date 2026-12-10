// Unified workgroup-tiled WebGPU compute shader for all Phase 2 hex-grid rules:
//   rule_id = 0: First CA in Hexagon (ee16673)
//   rule_id = 1: RGB Channel Hex CA (e841288)
//   rule_id = 2: Continuous Neighbor CA (5c27adc)
//   rule_id = 3: Young (1984) Local Activator-Inhibitor (80ab788, 6b3d7ed, 9d1579e)
//   rule_id = 4: Ring-Difference Continuous RGB Hex CA (3d63175..b4e5b1d)
//   rule_id = 5: Smooth Gaussian Hex-Lenia (normalized ring kernel + Gaussian growth bell)
//   rule_id = 6: General Binary 6-Neighbor Hex CA (B/S bitmasks + age/trail palettes)
//   rule_id = 7: Hex Generations / Excitable Media (B/S/C refractory states)
//   rule_id = 8: Cyclic Hex CA (K phases, threshold T)
//   rule_id = 9: Cyclic RGB Mandala (4-state 1-ring RGB promotion)
//   rule_id = 10: Anisotropic Elliptical Young (1984) Fig. 3 (aspect + angle)
//   rule_id = 11: Spatial Gradient Young (1984) (left-to-right w2(x) sweep, binary state in .a)
//   rule_id = 12: Jaguar Rosettes (2-field spots + broken melanin rims packed in .a)
//   rule_id = 13: Coupled 2-Channel Young Waves (asymmetric A <-> B packed in .a)
//   rule_id = 14: Smooth Radial-Bell Hex-Lenia (1/2/3-shell Gaussian bell, scalar in .a + colormap)
//   rule_id = 15: 3-Channel Cyclic Smooth Hex-Lenia (R -> G -> B -> R chasing organisms)

struct SimParams {
    grid_width: u32,
    grid_height: u32,
    rule_id: u32,
    inner_min: i32,
    inner_max: i32,
    outer_min: i32,
    outer_max: i32,
    outer_weight: f32,
    active_r: f32,
    active_g: f32,
    active_b: f32,
    band_min: f32,     // ring-lenia band lo / continuous-ca lo / gaussian mu
    band_max: f32,     // ring-lenia band hi / continuous-ca hi / gaussian sigma
    output_scale: f32, // ring-lenia scale / continuous-ca inv-divisor / gaussian dt
    aux_u0: u32,       // packed discrete CA params (B/S bitmasks, states, color mode, or K/T)
    aux_u1: u32,
};

@group(0) @binding(0) var<uniform> sp: SimParams;
@group(0) @binding(1) var<storage, read> current_colors: array<vec4f>;
@group(0) @binding(2) var<storage, read_write> next_colors: array<vec4f>;

const WG_SIZE: u32 = 8u;
const HALO: i32 = 10;
const TILE_DIM: i32 = 28; // 8 + 2 * 10
const TILE_CELLS: u32 = 784u; // 28 * 28 = 12,544 bytes (< 16 KB baseline WebGPU limit)

var<workgroup> tile: array<vec4f, 784>;

fn wrap_i32(v: i32, n: i32) -> i32 {
    let m = v % n;
    return select(m, m + n, m < 0);
}

fn wrap_index(x: i32, y: i32, w: i32, h: i32) -> u32 {
    return u32(wrap_i32(y, h)) * u32(w) + u32(wrap_i32(x, w));
}

fn tile_read(lx: i32, ly: i32) -> vec3f {
    return tile[u32(ly * TILE_DIM + lx)].rgb;
}

fn tile_read4(lx: i32, ly: i32) -> vec4f {
    return tile[u32(ly * TILE_DIM + lx)];
}

fn hsv_to_rgb(h: f32, s: f32, v: f32) -> vec3f {
    let k = vec3f(1.0, 2.0 / 3.0, 1.0 / 3.0);
    let p = abs(fract(vec3f(h) + k) * 6.0 - vec3f(3.0));
    return v * mix(vec3f(1.0), clamp(p - vec3f(1.0), vec3f(0.0), vec3f(1.0)), s);
}

fn cyclic_color(state: u32, k_states: u32) -> vec3f {
    if (k_states == 8u) {
        switch (state & 7u) {
            case 0u: { return vec3f(255.0, 56.0, 92.0) / 255.0; }
            case 1u: { return vec3f(255.0, 138.0, 42.0) / 255.0; }
            case 2u: { return vec3f(244.0, 224.0, 54.0) / 255.0; }
            case 3u: { return vec3f(72.0, 232.0, 96.0) / 255.0; }
            case 4u: { return vec3f(38.0, 226.0, 214.0) / 255.0; }
            case 5u: { return vec3f(46.0, 138.0, 255.0) / 255.0; }
            case 6u: { return vec3f(136.0, 76.0, 255.0) / 255.0; }
            default: { return vec3f(232.0, 62.0, 216.0) / 255.0; }
        }
    }
    return hsv_to_rgb(f32(state) / max(f32(k_states), 1.0), 0.84, 0.96);
}

fn lenia_palette(v: f32, pal_id: u32) -> vec3f {
    if (v <= 0.002) {
        return vec3f(0.0);
    }
    let t = clamp(v, 0.0, 1.0) * 4.0;
    let seg = min(u32(floor(t)), 3u);
    let f = fract(t);
    var c0 = vec3f(0.0);
    var c1 = vec3f(22.0, 36.0, 94.0);
    var c2 = vec3f(52.0, 124.0, 244.0);
    var c3 = vec3f(148.0, 224.0, 255.0);
    var c4 = vec3f(255.0, 252.0, 234.0);
    if (pal_id == 2u) {
        // Bio teal
        c1 = vec3f(14.0, 42.0, 82.0);
        c2 = vec3f(24.0, 146.0, 188.0);
        c3 = vec3f(96.0, 238.0, 198.0);
        c4 = vec3f(240.0, 255.0, 246.0);
    } else if (pal_id == 3u) {
        // Jade
        c1 = vec3f(16.0, 58.0, 52.0);
        c2 = vec3f(38.0, 154.0, 112.0);
        c3 = vec3f(150.0, 242.0, 148.0);
        c4 = vec3f(246.0, 255.0, 224.0);
    } else if (pal_id == 4u) {
        // Amethyst
        c1 = vec3f(44.0, 20.0, 92.0);
        c2 = vec3f(124.0, 62.0, 204.0);
        c3 = vec3f(222.0, 114.0, 246.0);
        c4 = vec3f(255.0, 236.0, 255.0);
    } else if (pal_id == 5u) {
        // Fire / Ember
        c1 = vec3f(76.0, 18.0, 60.0);
        c2 = vec3f(192.0, 46.0, 84.0);
        c3 = vec3f(252.0, 152.0, 54.0);
        c4 = vec3f(255.0, 248.0, 208.0);
    }
    var a = c0;
    var b = c1;
    if (seg == 1u) { a = c1; b = c2; }
    else if (seg == 2u) { a = c2; b = c3; }
    else if (seg == 3u) { a = c3; b = c4; }
    return mix(a, b, f) / 255.0;
}

@compute @workgroup_size(8, 8)
fn main(
    @builtin(global_invocation_id) gid: vec3u,
    @builtin(local_invocation_id) lid: vec3u,
    @builtin(workgroup_id) wgid: vec3u,
) {
    let w = i32(sp.grid_width);
    let h = i32(sp.grid_height);

    let origin_x = i32(wgid.x * WG_SIZE) - HALO;
    let origin_y = i32(wgid.y * WG_SIZE) - HALO;
    let flat_tid = lid.y * WG_SIZE + lid.x;

    for (var i = flat_tid; i < TILE_CELLS; i = i + 64u) {
        let tx = i32(i % u32(TILE_DIM));
        let ty = i32(i / u32(TILE_DIM));
        tile[i] = current_colors[wrap_index(origin_x + tx, origin_y + ty, w, h)];
    }

    workgroupBarrier();

    if (gid.x >= sp.grid_width || gid.y >= sp.grid_height) {
        return;
    }

    let cx = i32(lid.x) + HALO;
    let cy = i32(lid.y) + HALO;
    let par = i32(gid.y) & 1;
    let out_idx = gid.y * sp.grid_width + gid.x;

    // 1-ring rules (0, 1, 2)
    if (sp.rule_id <= 2u) {
        let sum =
            tile_read(cx - 1, cy) +
            tile_read(cx + 1, cy) +
            tile_read(cx - par, cy + 1) +
            tile_read(cx + 1 - par, cy + 1) +
            tile_read(cx - par, cy - 1) +
            tile_read(cx + 1 - par, cy - 1);

        var out_rgb = vec3f(0.0);

        if (sp.rule_id == 0u) {
            let total = sum.r + sum.g + sum.b;
            if (abs(total - 1.0) < 0.001) {
                out_rgb = vec3f(1.0, 0.0, 0.0);
            } else if (abs(total - 2.0) < 0.001) {
                out_rgb = vec3f(0.0, 1.0, 0.0);
            } else if (abs(total - 3.0) < 0.001) {
                out_rgb = vec3f(0.0, 0.0, 1.0);
            }
        } else if (sp.rule_id == 1u) {
            if (abs(sum.r - 1.0) < 0.001) {
                out_rgb = vec3f(0.0, 1.0, 0.0);
            } else if (abs(sum.g - 2.0) < 0.001) {
                out_rgb = vec3f(0.0, 0.0, 1.0);
            } else if (abs(sum.b - 3.0) < 0.001) {
                out_rgb = vec3f(1.0, 0.0, 0.0);
            } else if (abs(sum.r - 4.0) < 0.001) {
                out_rgb = vec3f(0.0, 1.0, 1.0);
            } else if (abs(sum.g - 5.0) < 0.001) {
                out_rgb = vec3f(1.0, 0.0, 1.0);
            } else if (abs(sum.b - 6.0) < 0.001) {
                out_rgb = vec3f(1.0, 1.0, 0.0);
            }
        } else {
            let total = sum.r + sum.g + sum.b;
            if (total > sp.band_min && total < sp.band_max) {
                out_rgb = clamp(sum * sp.output_scale, vec3f(0.0), vec3f(1.0));
            }
        }

        next_colors[out_idx] = vec4f(out_rgb, 1.0);
        return;
    }

    // 1-ring discrete Hex CA Zoo rules (6, 7, 8, 9) — state/age packed in .a channel
    if (sp.rule_id >= 6u && sp.rule_id <= 9u) {
        let self4 = tile_read4(cx, cy);
        let n0 = tile_read4(cx - 1, cy).a;
        let n1 = tile_read4(cx + 1, cy).a;
        let n2 = tile_read4(cx - par, cy + 1).a;
        let n3 = tile_read4(cx + 1 - par, cy + 1).a;
        let n4 = tile_read4(cx - par, cy - 1).a;
        let n5 = tile_read4(cx + 1 - par, cy - 1).a;

        if (sp.rule_id == 6u) {
            // General binary B/S 6-neighbor Hex CA
            let b_mask = sp.aux_u0 & 0xFFu;
            let s_mask = (sp.aux_u0 >> 8u) & 0xFFu;
            let c_mode = (sp.aux_u0 >> 16u) & 0xFFu;

            let thresh = select(0.5, 0.995, c_mode == 3u);
            let alive_self = self4.a >= thresh;
            let cnt =
                select(0u, 1u, n0 >= thresh) +
                select(0u, 1u, n1 >= thresh) +
                select(0u, 1u, n2 >= thresh) +
                select(0u, 1u, n3 >= thresh) +
                select(0u, 1u, n4 >= thresh) +
                select(0u, 1u, n5 >= thresh);

            let bit = 1u << cnt;
            let next_alive = select((b_mask & bit) != 0u, (s_mask & bit) != 0u, alive_self);

            var out_rgb = vec3f(0.0);
            var out_a: f32 = 0.0;

            if (c_mode == 0u) {
                // Snowflake: age-colored cyan -> violet core
                if (next_alive) {
                    out_a = min(self4.a + 1.0, 50.0);
                    let t = clamp(out_a / 42.0, 0.0, 1.0);
                    out_rgb = vec3f(
                        (35.0 + 210.0 * pow(t, 1.6)) / 255.0,
                        (175.0 + 75.0 * sin(t * 3.14159265)) / 255.0,
                        (255.0 - 15.0 * t) / 255.0,
                    );
                }
            } else if (c_mode == 1u) {
                // Parity Replicator: coral -> warm gold
                if (next_alive) {
                    out_a = min(self4.a + 1.0, 12.0);
                    let t = clamp(out_a / 4.0, 0.0, 1.0);
                    out_rgb = vec3f(
                        (248.0 - 18.0 * t) / 255.0,
                        (128.0 + 94.0 * t) / 255.0,
                        (76.0 + 132.0 * t) / 255.0,
                    );
                }
            } else if (c_mode == 2u) {
                // Coral: emerald body + pink active tips
                if (next_alive) {
                    out_a = min(self4.a + 1.0, 20.0);
                    if (out_a <= 2.5) {
                        out_rgb = vec3f(235.0, 170.0, 178.0) / 255.0;
                    } else {
                        out_rgb = vec3f(106.0, 206.0, 152.0) / 255.0;
                    }
                }
            } else if (c_mode == 3u) {
                // Bays Hex-Life: bright white cells + decaying indigo wakes
                if (next_alive) {
                    out_a = 1.0;
                    out_rgb = vec3f(235.0, 240.0, 255.0) / 255.0;
                } else {
                    let w = min(self4.a * 0.80, 0.95);
                    if (w > 0.01) {
                        out_a = w;
                        out_rgb = vec3f(
                            (75.0 * pow(w, 1.4)) / 255.0,
                            (88.0 * pow(w, 1.4)) / 255.0,
                            (180.0 * pow(w, 1.1)) / 255.0,
                        );
                    }
                }
            } else {
                // Maze: warm golden amber
                if (next_alive) {
                    out_a = 1.0;
                    out_rgb = vec3f(244.0, 180.0, 42.0) / 255.0;
                }
            }

            next_colors[out_idx] = vec4f(out_rgb, out_a);
            return;
        }

        if (sp.rule_id == 7u) {
            // Hex Generations / Excitable Waves (B/S/C refractory states)
            let b_mask = sp.aux_u0 & 0xFFu;
            let s_mask = (sp.aux_u0 >> 8u) & 0xFFu;
            let states = max((sp.aux_u0 >> 16u) & 0xFFu, 3u);
            let c_mode = (sp.aux_u0 >> 24u) & 0xFFu;

            let s = u32(round(max(self4.a, 0.0)));
            let cnt =
                select(0u, 1u, u32(round(max(n0, 0.0))) == 1u) +
                select(0u, 1u, u32(round(max(n1, 0.0))) == 1u) +
                select(0u, 1u, u32(round(max(n2, 0.0))) == 1u) +
                select(0u, 1u, u32(round(max(n3, 0.0))) == 1u) +
                select(0u, 1u, u32(round(max(n4, 0.0))) == 1u) +
                select(0u, 1u, u32(round(max(n5, 0.0))) == 1u);

            var next_s: u32 = 0u;
            let bit = 1u << cnt;
            if (s == 0u) {
                next_s = select(0u, 1u, (b_mask & bit) != 0u);
            } else if (s == 1u) {
                next_s = select(2u, 1u, (s_mask & bit) != 0u);
            } else if (s + 1u < states) {
                next_s = s + 1u;
            } else {
                next_s = 0u;
            }

            var out_rgb = vec3f(0.0);
            if (c_mode == 0u) {
                // Brian's Brain: electric cyan firing -> deep blue refractory
                if (next_s == 1u) {
                    out_rgb = vec3f(195.0, 245.0, 255.0) / 255.0;
                } else if (next_s >= 2u) {
                    let frac = 1.0 - f32(next_s - 2u) / max(f32(states - 2u), 1.0);
                    out_rgb = mix(vec3f(18.0, 36.0, 95.0), vec3f(38.0, 96.0, 212.0), frac) / 255.0;
                }
            } else {
                // Excitable Waves (Greenberg-Hastings palette)
                if (next_s == 1u) {
                    out_rgb = vec3f(255.0, 248.0, 212.0) / 255.0;
                } else if (next_s == 2u) {
                    out_rgb = vec3f(252.0, 152.0, 62.0) / 255.0;
                } else if (next_s == 3u) {
                    out_rgb = vec3f(188.0, 62.0, 92.0) / 255.0;
                } else if (next_s == 4u) {
                    out_rgb = vec3f(86.0, 28.0, 98.0) / 255.0;
                } else if (next_s >= 5u) {
                    out_rgb = vec3f(34.0, 18.0, 56.0) / 255.0;
                }
            }

            next_colors[out_idx] = vec4f(out_rgb, f32(next_s));
            return;
        }

        if (sp.rule_id == 8u) {
            // Cyclic Hex CA: advance s -> (s + 1) % K if >= T neighbors hold (s + 1) % K
            let k_states = max(sp.aux_u0 & 0xFFu, 2u);
            let threshold = max((sp.aux_u0 >> 8u) & 0xFFu, 1u);
            let s = u32(round(max(self4.a, 0.0))) % k_states;
            let nxt = (s + 1u) % k_states;
            let cnt =
                select(0u, 1u, (u32(round(max(n0, 0.0))) % k_states) == nxt) +
                select(0u, 1u, (u32(round(max(n1, 0.0))) % k_states) == nxt) +
                select(0u, 1u, (u32(round(max(n2, 0.0))) % k_states) == nxt) +
                select(0u, 1u, (u32(round(max(n3, 0.0))) % k_states) == nxt) +
                select(0u, 1u, (u32(round(max(n4, 0.0))) % k_states) == nxt) +
                select(0u, 1u, (u32(round(max(n5, 0.0))) % k_states) == nxt);
            let next_s = select(s, nxt, cnt >= threshold);
            next_colors[out_idx] = vec4f(cyclic_color(next_s, k_states), f32(next_s));
            return;
        }

        // rule_id == 9u: Cyclic RGB Mandala (4-state 1-ring promotion)
        let s = u32(round(max(self4.a, 0.0)));
        var c1: u32 = 0u;
        var c2: u32 = 0u;
        var c3: u32 = 0u;
        let ns = array<u32, 6>(
            u32(round(max(n0, 0.0))),
            u32(round(max(n1, 0.0))),
            u32(round(max(n2, 0.0))),
            u32(round(max(n3, 0.0))),
            u32(round(max(n4, 0.0))),
            u32(round(max(n5, 0.0))),
        );
        for (var k = 0u; k < 6u; k = k + 1u) {
            let v = ns[k];
            if (v == 1u) { c1 = c1 + 1u; }
            else if (v == 2u) { c2 = c2 + 1u; }
            else if (v == 3u) { c3 = c3 + 1u; }
        }
        let tot = c1 + c2 + c3;
        var next_s: u32 = s;
        if (s == 0u) {
            if (tot == 1u) {
                next_s = select(select(3u, 2u, c2 == 1u), 1u, c1 == 1u);
            } else if (tot == 2u) {
                next_s = ((c1 + c2 * 2u + c3 * 3u) % 3u) + 1u;
            } else {
                next_s = 0u;
            }
        } else {
            if (tot >= 5u) {
                next_s = 0u;
            } else if (tot >= 2u) {
                next_s = select(select(1u, 3u, s == 2u), 2u, s == 1u);
            }
        }
        var out_rgb = vec3f(0.0);
        if (next_s == 1u) { out_rgb = vec3f(248.0, 44.0, 52.0) / 255.0; }
        else if (next_s == 2u) { out_rgb = vec3f(34.0, 228.0, 72.0) / 255.0; }
        else if (next_s == 3u) { out_rgb = vec3f(36.0, 108.0, 255.0) / 255.0; }
        next_colors[out_idx] = vec4f(out_rgb, f32(next_s));
        return;
    }

    // rule_id == 10u: Anisotropic Elliptical Young (1984) Fig. 3 (zebra stripes at arbitrary angle)
    if (sp.rule_id == 10u) {
        let aspect = max(sp.band_min, 1.0);
        let angle = sp.band_max;
        let cos_a = cos(angle);
        let sin_a = sin(angle);
        let ry_in = min(f32(sp.inner_max) * 0.86, 4.6);
        let rx_in = max(ry_in / aspect, 0.75);
        let ry_out = min(f32(sp.outer_max) * 0.86, 8.6);
        let rx_out = max(ry_out / aspect, 1.5);
        let inv_rx_in2 = 1.0 / (rx_in * rx_in);
        let inv_ry_in2 = 1.0 / (ry_in * ry_in);
        let inv_rx_out2 = 1.0 / (rx_out * rx_out);
        let inv_ry_out2 = 1.0 / (ry_out * ry_out);

        let base_shift = (par + (par & 1)) >> 1;
        var s_acc: f32 = 0.0;
        for (var dr = -HALO; dr <= HALO; dr = dr + 1) {
            let nr = par + dr;
            let new_shift = (nr + (nr & 1)) >> 1;
            let shift_diff = new_shift - base_shift;
            let ey = f32(dr) * 0.8660254;
            for (var dx = -HALO; dx <= HALO; dx = dx + 1) {
                if (dx == 0 && dr == 0) {
                    continue;
                }
                let dq = dx - shift_diff;
                let ex = f32(dq) + 0.5 * f32(dr);
                let ux = ex * cos_a + ey * sin_a;
                let uy = -ex * sin_a + ey * cos_a;
                let d_in = ux * ux * inv_rx_in2 + uy * uy * inv_ry_in2;
                if (d_in <= 1.0) {
                    s_acc = s_acc + tile_read(cx + dx, cy + dr).r;
                } else {
                    let d_out = ux * ux * inv_rx_out2 + uy * uy * inv_ry_out2;
                    if (d_out <= 1.0) {
                        s_acc = s_acc + sp.outer_weight * tile_read(cx + dx, cy + dr).r;
                    }
                }
            }
        }
        if (s_acc > 0.0) {
            next_colors[out_idx] = vec4f(sp.active_r, sp.active_g, sp.active_b, 1.0);
        } else if (s_acc < 0.0) {
            next_colors[out_idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        } else {
            next_colors[out_idx] = vec4f(tile_read(cx, cy), 1.0);
        }
        return;
    }

    // rule_id == 12u: Jaguar Rosettes (2-field spots A + broken melanin rims B packed in .a ∈ {0..3})
    if (sp.rule_id == 12u) {
        let max_r = min(max(sp.inner_max, sp.outer_max), HALO);
        let base_shift = (par + (par & 1)) >> 1;
        let self_s = u32(round(max(tile_read4(cx, cy).a, 0.0)));
        let self_a = f32(self_s & 1u);
        let self_b = f32((self_s >> 1u) & 1u);

        var a_in: f32 = 0.0;
        var a_out: f32 = 0.0;
        var a_rim_in: f32 = 0.0;
        var a_rim_out: f32 = 0.0;
        var b_in: f32 = 0.0;
        var b_out: f32 = 0.0;

        for (var dq = -max_r; dq <= max_r; dq = dq + 1) {
            let dr_min = max(-max_r, -dq - max_r);
            let dr_max = min(max_r, -dq + max_r);
            for (var dr = dr_min; dr <= dr_max; dr = dr + 1) {
                let dist = max(abs(dq), max(abs(dr), abs(dq + dr)));
                if (dist == 0) {
                    continue;
                }
                let nr = par + dr;
                let new_shift = (nr + (nr & 1)) >> 1;
                let dx = dq + new_shift - base_shift;
                let st = u32(round(max(tile_read4(cx + dx, cy + dr).a, 0.0)));
                let na = f32(st & 1u);
                let nb = f32((st >> 1u) & 1u);

                if (dist >= sp.inner_min && dist <= sp.inner_max) { a_in = a_in + na; }
                if (dist >= sp.outer_min && dist <= sp.outer_max) { a_out = a_out + na; }
                if (dist <= 2) { a_rim_in = a_rim_in + na; b_in = b_in + nb; }
                if (dist >= 3 && dist <= 6) { a_rim_out = a_rim_out + na; }
                if (dist >= 3 && dist <= 5) { b_out = b_out + nb; }
            }
        }

        let sa = a_in + a_out * sp.outer_weight;
        let next_a = select(select(u32(self_a), 0u, sa < 0.0), 1u, sa > 0.0);

        let rim_drive = a_rim_in - 2.2 * self_a - 0.22 * a_rim_out;
        let rim_strength = max(sp.band_min, 0.2);
        let sb = b_in - 0.34 * b_out + rim_strength * rim_drive;
        let next_b = select(select(u32(self_b), 0u, sb < -0.4), 1u, sb > 0.4);

        let next_s = next_a | (next_b << 1u);
        var out_rgb = vec3f(194.0, 140.0, 62.0) / 255.0; // warm ochre pelt
        if (next_b == 1u) {
            out_rgb = vec3f(20.0, 14.0, 12.0) / 255.0; // broken melanin rim
        } else if (next_a == 1u) {
            out_rgb = vec3f(138.0, 86.0, 30.0) / 255.0; // tawny rosette core
        }
        next_colors[out_idx] = vec4f(out_rgb, f32(next_s));
        return;
    }

    // rule_id == 13u: Coupled 2-Channel Young Waves (asymmetric A <-> B packed in .a ∈ {0..3})
    if (sp.rule_id == 13u) {
        let max_r = min(max(sp.inner_max, sp.outer_max), HALO);
        let base_shift = (par + (par & 1)) >> 1;
        let self_s = u32(round(max(tile_read4(cx, cy).a, 0.0)));
        let self_a = self_s & 1u;
        let self_b = (self_s >> 1u) & 1u;

        var a_in: f32 = 0.0;
        var a_out: f32 = 0.0;
        var b_in: f32 = 0.0;
        var b_out: f32 = 0.0;

        for (var dq = -max_r; dq <= max_r; dq = dq + 1) {
            let dr_min = max(-max_r, -dq - max_r);
            let dr_max = min(max_r, -dq + max_r);
            for (var dr = dr_min; dr <= dr_max; dr = dr + 1) {
                let dist = max(abs(dq), max(abs(dr), abs(dq + dr)));
                if (dist == 0) {
                    continue;
                }
                let in_inner = dist >= sp.inner_min && dist <= sp.inner_max;
                let in_outer = dist >= sp.outer_min && dist <= sp.outer_max;
                if (!in_inner && !in_outer) {
                    continue;
                }
                let nr = par + dr;
                let new_shift = (nr + (nr & 1)) >> 1;
                let dx = dq + new_shift - base_shift;
                let st = u32(round(max(tile_read4(cx + dx, cy + dr).a, 0.0)));
                let na = f32(st & 1u);
                let nb = f32((st >> 1u) & 1u);
                if (in_inner) { a_in = a_in + na; b_in = b_in + nb; }
                if (in_outer) { a_out = a_out + na; b_out = b_out + nb; }
            }
        }

        let inhibit_ba = sp.band_min;  // B inhibits A (e.g. 0.52)
        let activate_ab = sp.band_max; // A activates B (e.g. 0.42)
        let sa = a_in + sp.outer_weight * a_out - inhibit_ba * b_in;
        let sb = b_in + (sp.outer_weight - 0.18) * b_out + activate_ab * a_in;
        let next_a = select(select(self_a, 0u, sa < -0.5), 1u, sa > 0.5);
        let next_b = select(select(self_b, 0u, sb < -0.5), 1u, sb > 0.5);
        let next_s = next_a | (next_b << 1u);

        var out_rgb = vec3f(0.0);
        if (next_a == 1u && next_b == 1u) {
            out_rgb = vec3f(240.0, 232.0, 255.0) / 255.0;
        } else if (next_a == 1u) {
            out_rgb = vec3f(52.0, 218.0, 245.0) / 255.0;
        } else if (next_b == 1u) {
            out_rgb = vec3f(242.0, 74.0, 146.0) / 255.0;
        }
        next_colors[out_idx] = vec4f(out_rgb, f32(next_s));
        return;
    }

    // rule_id == 14u: Smooth Radial-Bell Hex-Lenia (1/2/3-shell Gaussian bell, scalar in .a)
    if (sp.rule_id == 14u) {
        let R = min(max(sp.inner_max, 3), HALO);
        let r_f = f32(R);
        let num_shells = max(sp.aux_u0 & 0xFFu, 1u);
        let pal_id = max((sp.aux_u0 >> 8u) & 0xFFu, 1u);
        let w_shell = max(abs(sp.outer_weight), 0.05);
        let base_shift = (par + (par & 1)) >> 1;

        var sum_val: f32 = 0.0;
        var sum_wt: f32 = 0.0;
        for (var dq = -R; dq <= R; dq = dq + 1) {
            let dr_min = max(-R, -dq - R);
            let dr_max = min(R, -dq + R);
            for (var dr = dr_min; dr <= dr_max; dr = dr + 1) {
                if (dq == 0 && dr == 0) {
                    continue;
                }
                let ex = f32(dq) + 0.5 * f32(dr);
                let ey = f32(dr) * 0.8660254;
                let rn = length(vec2f(ex, ey)) / r_f;
                if (rn >= 1.0) {
                    continue;
                }
                let br = f32(num_shells) * rn;
                let s_idx = min(u32(floor(br)), num_shells - 1u);
                let frac = br - f32(s_idx);
                let beta = select(select(sp.active_b, sp.active_g, s_idx == 1u), sp.active_r, s_idx == 0u);
                let d_sh = (frac - 0.5) / w_shell;
                let wt = beta * exp(-0.5 * d_sh * d_sh);
                if (wt < 0.0001) {
                    continue;
                }
                let nr = par + dr;
                let dx = dq + ((nr + (nr & 1)) >> 1) - base_shift;
                sum_val = sum_val + wt * tile_read4(cx + dx, cy + dr).a;
                sum_wt = sum_wt + wt;
            }
        }

        let u = sum_val / max(sum_wt, 1e-5);
        let mu = sp.band_min;
        let sigma = max(sp.band_max, 0.004);
        let dt = sp.output_scale;
        let diff = (u - mu) / sigma;
        let growth = 2.0 * exp(-0.5 * diff * diff) - 1.0;
        let next_v = clamp(tile_read4(cx, cy).a + dt * growth, 0.0, 1.0);
        next_colors[out_idx] = vec4f(lenia_palette(next_v, pal_id), next_v);
        return;
    }

    // rule_id == 15u: 3-Channel Cyclic Smooth Hex-Lenia (R -> G -> B -> R smooth bell chase)
    if (sp.rule_id == 15u) {
        let R = min(max(sp.inner_max, 3), HALO);
        let r_f = f32(R);
        let w_shell = 0.15;
        let base_shift = (par + (par & 1)) >> 1;

        var sum_rgb = vec3f(0.0);
        var sum_wt: f32 = 0.0;
        for (var dq = -R; dq <= R; dq = dq + 1) {
            let dr_min = max(-R, -dq - R);
            let dr_max = min(R, -dq + R);
            for (var dr = dr_min; dr <= dr_max; dr = dr + 1) {
                if (dq == 0 && dr == 0) {
                    continue;
                }
                let ex = f32(dq) + 0.5 * f32(dr);
                let ey = f32(dr) * 0.8660254;
                let rn = length(vec2f(ex, ey)) / r_f;
                if (rn >= 1.0) {
                    continue;
                }
                let d_sh = (rn - 0.5) / w_shell;
                let wt = exp(-0.5 * d_sh * d_sh);
                if (wt < 0.0001) {
                    continue;
                }
                let nr = par + dr;
                let dx = dq + ((nr + (nr & 1)) >> 1) - base_shift;
                sum_rgb = sum_rgb + wt * tile_read(cx + dx, cy + dr);
                sum_wt = sum_wt + wt;
            }
        }

        let u = sum_rgb / max(sum_wt, 1e-5);
        let curr = tile_read(cx, cy);
        let mu = sp.band_min;
        let sigma = max(sp.band_max, 0.005);
        let dt = sp.output_scale;
        let chase = max(sp.outer_weight, 0.0);
        let diff = (u - vec3f(mu)) / sigma;
        let g_self = 2.0 * exp(-0.5 * diff * diff) - vec3f(1.0);
        let g_pred = vec3f(u.b - u.g, u.r - u.b, u.g - u.r);
        let next_c = clamp(curr + dt * (0.75 * g_self + chase * g_pred), vec3f(0.0), vec3f(1.0));
        next_colors[out_idx] = vec4f(next_c, 1.0);
        return;
    }

    // Single-pass axial (dq, dr) ring summation for Young (1984), Spatial Gradient, Ring-Lenia & Gaussian Lenia
    let max_r = min(max(sp.inner_max, sp.outer_max), HALO);
    let base_shift = (par + (par & 1)) >> 1;

    var inner_sum = vec3f(0.0);
    var outer_sum = vec3f(0.0);
    var inner_a: f32 = 0.0;
    var outer_a: f32 = 0.0;
    var inner_count: f32 = 0.0;
    var outer_count: f32 = 0.0;

    for (var dq = -max_r; dq <= max_r; dq = dq + 1) {
        let dr_min = max(-max_r, -dq - max_r);
        let dr_max = min(max_r, -dq + max_r);
        for (var dr = dr_min; dr <= dr_max; dr = dr + 1) {
            let dist = max(abs(dq), max(abs(dr), abs(dq + dr)));
            if (dist == 0) {
                continue;
            }
            let in_inner = dist >= sp.inner_min && dist <= sp.inner_max;
            let in_outer = dist >= sp.outer_min && dist <= sp.outer_max;
            if (!in_inner && !in_outer) {
                continue;
            }

            let nr = par + dr;
            let new_shift = (nr + (nr & 1)) >> 1;
            let dx = dq + new_shift - base_shift;
            let c4 = tile_read4(cx + dx, cy + dr);

            if (in_inner) {
                inner_sum = inner_sum + c4.rgb;
                inner_a = inner_a + c4.a;
                inner_count = inner_count + 1.0;
            }
            if (in_outer) {
                outer_sum = outer_sum + c4.rgb;
                outer_a = outer_a + c4.a;
                outer_count = outer_count + 1.0;
            }
        }
    }

    if (sp.rule_id == 3u) {
        // Young (1984): scalar activator-inhibitor (+ optional bias in band_min)
        let s = inner_sum.r + outer_sum.r * sp.outer_weight + sp.band_min * max(sp.active_r, 0.1);
        if (s > 0.0) {
            next_colors[out_idx] = vec4f(sp.active_r, sp.active_g, sp.active_b, 1.0);
        } else if (s < 0.0) {
            next_colors[out_idx] = vec4f(0.0, 0.0, 0.0, 1.0);
        } else {
            next_colors[out_idx] = vec4f(tile_read(cx, cy), 1.0);
        }
        return;
    }

    if (sp.rule_id == 11u) {
        // Spatial Gradient Young (1984): w2(x) sweeps linearly from band_min (left) to band_max (right)
        let x_norm = f32(gid.x) / max(f32(sp.grid_width - 1u), 1.0);
        let w2_local = mix(sp.band_min, sp.band_max, x_norm);
        let s = inner_a + outer_a * w2_local;
        let cur_a = tile_read4(cx, cy).a;
        let next_a = select(select(cur_a, 0.0, s < 0.0), 1.0, s > 0.0);
        var out_rgb = vec3f(0.0);
        if (next_a > 0.5) {
            out_rgb = mix(vec3f(248.0, 188.0, 74.0), vec3f(86.0, 216.0, 196.0), x_norm) / 255.0;
        }
        next_colors[out_idx] = vec4f(out_rgb, next_a);
        return;
    }

    if (sp.rule_id == 5u) {
        // Smooth Gaussian Hex-Lenia (continuous normalized potential + bell growth)
        let mu = sp.band_min;
        let sigma = max(sp.band_max, 0.005);
        let dt = sp.output_scale;
        let pal_id = sp.aux_u0 & 0xFFu;
        if (pal_id > 0u) {
            // Single-species scalar field in .a mapped through scientific colormap
            let curr_a = tile_read4(cx, cy).a;
            let u_a = (inner_a / max(inner_count, 1.0)) + (outer_a / max(outer_count, 1.0)) * sp.outer_weight;
            let diff_a = (u_a - mu) / sigma;
            let growth_a = 2.0 * exp(-0.5 * diff_a * diff_a) - 1.0;
            let next_a = clamp(curr_a + dt * growth_a, 0.0, 1.0);
            next_colors[out_idx] = vec4f(lenia_palette(next_a, pal_id), next_a);
            return;
        }
        let curr = tile_read(cx, cy);
        let u = (inner_sum / max(inner_count, 1.0)) + (outer_sum / max(outer_count, 1.0)) * sp.outer_weight;
        let diff = (u - vec3f(mu)) / sigma;
        let growth = 2.0 * exp(-0.5 * diff * diff) - vec3f(1.0);
        let next_c = clamp(curr + dt * growth, vec3f(0.0), vec3f(1.0));
        next_colors[out_idx] = vec4f(next_c, 1.0);
        return;
    }

    // rule_id == 4: Original Continuous RGB Ring-Difference CA (3d63175..b4e5b1d)
    let combined = inner_sum + outer_sum * sp.outer_weight;
    let lo = sp.band_min;
    let hi = sp.band_max;
    if (
        combined.r > lo && combined.r < hi &&
        combined.g > lo && combined.g < hi &&
        combined.b > lo && combined.b < hi
    ) {
        next_colors[out_idx] = vec4f(clamp(combined * sp.output_scale, vec3f(0.0), vec3f(1.0)), 1.0);
    } else {
        next_colors[out_idx] = vec4f(0.0, 0.0, 0.0, 1.0);
    }
}
