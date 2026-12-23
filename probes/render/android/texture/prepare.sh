#!/bin/sh
# Compile optional Vulkan RGBA image experiment into "$OUT/host/vulkan_android.o".
# Invoked from probes/render with OUT, NDK_CC, GLSLC, and UI_ANDROID_PKG set.
set -eu
PROBE_VIDEO=${PROBE_VIDEO:-0}

fail() { echo "texture/prepare.sh: error: $*" >&2; exit 1; }
[ -n "${OUT:-}" ] || fail "OUT is not set"
[ -n "${NDK_CC:-}" ] || fail "NDK_CC is not set"
[ -n "${UI_ANDROID_PKG:-}" ] || fail "UI_ANDROID_PKG is not set"
[ -x "$NDK_CC" ] || fail "NDK_CC not executable: $NDK_CC"
[ -f "$UI_ANDROID_PKG/host/vulkan_android.c" ] || fail "missing $UI_ANDROID_PKG/host/vulkan_android.c"

TEX_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
[ -x "${GLSLC:-}" ] || fail "missing NDK glslc"
WORK="$OUT/texture"
mkdir -p "$WORK"

"$GLSLC" --target-env=vulkan1.1 -O "$TEX_DIR/image.vert" -o "$WORK/image.vert.spv"
"$GLSLC" --target-env=vulkan1.1 -O "$TEX_DIR/image.frag" -o "$WORK/image.frag.spv"

emit_spv() {
    printf 'static const uint32_t %s[] = {\n' "$1"
    od -An -tx4 -v "$2" | awk '{ for (i = 1; i <= NF; i++) printf "    0x%su,\n", $i }'
    printf '};\n'
}
{
    printf '#pragma once\n#include <stdint.h>\n'
    emit_spv k_blood_android_image_vert_spv "$WORK/image.vert.spv"
    emit_spv k_blood_android_image_frag_spv "$WORK/image.frag.spv"
} > "$WORK/image_shaders_spv.h"

awk '
{
    l = $0
    if (l == "#include \"vulkan_text_android.h\"") { print; print "typedef struct BloodVkImageExp BloodVkImageExp;"; m1++; next }
    if (l == "    BloodVkText *text_pass;") { print; print "    BloodVkImageExp *img_pass;"; m2++; next }
    if (l == "static uint32_t vk_unpack_quads(") { print "#include \"vk_image_exp.h\""; print; m3++; next }
    if (l == "    if (r->text_pass != NULL && !r->text_disabled && !blood_vk_text_rebuild_pipeline(r->text_pass, r->render_pass, &text_dev_lost)) {") {
        print "    bool img_dev_lost = false;"
        print "    if (r->img_pass != NULL && !blood_vk_image_exp_rebuild_pipeline(r->img_pass, r->render_pass, &img_dev_lost) && img_dev_lost) { r->device_lost = true; return false; }"
        print; m4++; next
    }
    if (l == "    const BloodVkTextFramePrep *tprep) {") { print "    const BloodVkTextFramePrep *tprep, const BloodVkImageExpPrep *iprep) {"; m5++; next }
    if (l == "        blood_vk_text_record_upload(r->text_pass, f->cmd_buf, frame_idx, tprep->upload_y0, tprep->upload_y1);") {
        print; print "    }"; print "    if (iprep->cover_upload || iprep->video_upload) { blood_vk_image_exp_record_upload(r->img_pass, f->cmd_buf, iprep);"; m6++; next
    }
    if (l == "    if (draw_nq > 0u || tprep->total_quads > 0u) {") { print "    if (draw_nq > 0u || tprep->total_quads > 0u || iprep->total_imgs > 0u) {"; m7++; next }
    if (l == "            if (tprep->band_counts[b] > 0u) {") {
        print "            if (iprep->band_counts[b] > 0u) { blood_vk_image_exp_draw_band(r->img_pass, f->cmd_buf, frame_idx, &tpc, iprep, b); bound = 3u; }"
        print; m8++; next
    }
    if (l == "            blood_vk_text_destroy(r->text_pass, true);") { print; print "            blood_vk_image_exp_destroy(r->img_pass, true); r->img_pass = NULL;"; m9++; next }
    if (l == "            blood_vk_text_destroy(r->text_pass, false);") { print; print "            blood_vk_image_exp_destroy(r->img_pass, false); r->img_pass = NULL;"; m10++; next }
    if (l == "    JavaVM *vm = vk_copy_jvm();") {
        print "    BloodVkImageExpVk ivk = { .base = { .device = r->device, .mem_props = r->mem_props }, .CmdDraw = r->vk.CmdDraw };"
        print "#define BLOOD_VK_COPY_IMG_FN(s) ivk.base.s = r->vk.s;"
        print "    BLOOD_VK_TEXT_FNS(BLOOD_VK_COPY_IMG_FN)"
        print "#undef BLOOD_VK_COPY_IMG_FN"
        print "    bool img_dev_lost = false;"
        print "    r->img_pass = blood_vk_image_exp_create(&ivk, r->render_pass, &img_dev_lost);"
        print "    if (img_dev_lost) { r->device_lost = true; goto fail; }"
        print; m11++; next
    }
    if (l == "    BloodVkTextFramePrep tprep = { 0 };") {
        print "    BloodVkImageExpPrep iprep = { 0 };"
        print "    blood_vk_image_exp_prepare(r->img_pass, r->frame_index, images, nm, clips, fb_cn, &iprep);"
        print; m12++; next
    }
    if (l == "    if (!vk_record_frame(r, f, r->frame_index, img_idx, draw_nq, quad_bands, &tprep)) {") {
        print "    if (!vk_record_frame(r, f, r->frame_index, img_idx, draw_nq, quad_bands, &tprep, &iprep)) {"; m13++; next
    }
    if (l == "    if (r->text_pass != NULL && !r->text_disabled && tprep.has_upload) blood_vk_text_commit_submit(r->text_pass, true);") {
        print; print "    if (r->img_pass != NULL) blood_vk_image_exp_commit_submit(r->img_pass, &iprep);"; m14++; next
    }
    print
}
END {
    if (m1!=1||m2!=1||m3!=1||m4!=1||m5!=1||m6!=1||m7!=1||m8!=1||m9!=1||m10!=1||m11!=1||m12!=1||m13!=1||m14!=1) {
        printf "anchor mismatch: %d %d %d %d %d %d %d %d %d %d %d %d %d %d\n", m1,m2,m3,m4,m5,m6,m7,m8,m9,m10,m11,m12,m13,m14 > "/dev/stderr"
        exit 1
    }
}' "$UI_ANDROID_PKG/host/vulkan_android.c" > "$WORK/vulkan_android_exp.c"

"$NDK_CC" -std=c23 -Wall -Wextra -Werror -fPIC -O2 -fvisibility=hidden -c \
    -DPROBE_VIDEO="$PROBE_VIDEO" -I "$WORK" -I "$TEX_DIR" -I "$UI_ANDROID_PKG/host" -I "$OUT/include/android/host" \
    "$WORK/vulkan_android_exp.c" -o "$WORK/vulkan_android.o.tmp"
mv -f "$WORK/vulkan_android.o.tmp" "$OUT/host/vulkan_android.o"

if [ "$PROBE_VIDEO" = 1 ]; then
    # The activity owns the asset manager. Fill staging before the first present.
    awk '
        { print }
        $0 == "        BloodAndroidRenderer *r = ops.create(win, w_px, h_px, scale);" {
            print "        extern void probe_load_clip(BloodAndroidRenderer *, AAssetManager *);"
            print "        if (r != NULL && !host->destroyed && host->activity != NULL) probe_load_clip(r, host->activity->assetManager);"
            matches++
        }
        END { if (matches != 1) exit 1 }
    ' "$UI_ANDROID_PKG/host/native_activity.c" > "$WORK/native_activity_video.c"
    "$NDK_CC" -std=c23 -Wall -Wextra -Werror -fPIC -O2 -fvisibility=hidden -c \
        -I "$UI_ANDROID_PKG/host" -I "$OUT/include/android/host" \
        "$WORK/native_activity_video.c" -o "$OUT/host/native_activity.o"
fi
