#version 450

layout(push_constant) uniform Pc {
    vec2 viewport_dp;
    float scale;
    uint flags;
} pc;

layout(location = 0) in vec4 in_rect;
layout(location = 1) in vec4 in_uv;
layout(location = 2) in vec4 in_tint;
layout(location = 3) in vec4 in_clip;
layout(location = 4) in vec4 in_clip_radii;

layout(location = 0) out vec2 v_pt;
layout(location = 1) out vec2 v_uv;
layout(location = 2) flat out vec4 v_tint;
layout(location = 3) flat out vec4 v_clip;
layout(location = 4) flat out vec4 v_clip_radii;

const vec2 k_corners[6] = vec2[6](
    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
    vec2(1.0, 0.0), vec2(1.0, 1.0), vec2(0.0, 1.0)
);

void main() {
    v_tint = in_tint;
    v_clip = in_clip;
    v_clip_radii = in_clip_radii;
    if (!(in_rect.z > 0.0 && in_rect.w > 0.0) || !(pc.viewport_dp.x > 0.0 && pc.viewport_dp.y > 0.0)) {
        v_pt = vec2(0.0);
        v_uv = vec2(0.0);
        gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
        return;
    }
    vec2 corner = k_corners[gl_VertexIndex];
    v_pt = in_rect.xy + in_rect.zw * corner;
    v_uv = mix(in_uv.xy, in_uv.zw, corner);
    vec2 ndc = (v_pt / pc.viewport_dp) * 2.0 - 1.0;
    uint rot = pc.flags & 3u;
    if (rot == 1u) ndc = vec2(-ndc.y, ndc.x);
    else if (rot == 2u) ndc = -ndc;
    else if (rot == 3u) ndc = vec2(ndc.y, -ndc.x);
    gl_Position = vec4(ndc, 0.0, 1.0);
}
