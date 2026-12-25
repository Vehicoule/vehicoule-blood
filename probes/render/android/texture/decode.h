// Debug predecode probe: decode a known H264 constrained-baseline fixture from an
// uncompressed mp4 asset subrange into 9 contiguous 320x180 RGBA frames.
// fd stays owned by the caller; this function never closes it.
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <time.h>
#include <sys/types.h>

#include <android/log.h>
#include <android/hardware_buffer.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#include <media/NdkImage.h>
#include <media/NdkImageReader.h>

#define PROBE_DECODE_TAG     "VehicouleDecode"
#define PROBE_DECODE_W       320
#define PROBE_DECODE_H       180
#define PROBE_DECODE_FRAMES  9u
#define PROBE_DECODE_FRAME_BYTES ((size_t)PROBE_DECODE_W * (size_t)PROBE_DECODE_H * 4u)
#define PROBE_DECODE_TOTAL_BYTES (PROBE_DECODE_FRAME_BYTES * PROBE_DECODE_FRAMES)
#define PROBE_DECODE_BUDGET_US   1500000  // 1.5 s wall-clock across the whole decode
#define PROBE_DECODE_POLL_US     10000    // 10 ms per codec dequeue call
#define PROBE_DECODE_FRAME_US    100000   // 10 fps -> 100 ms per frame
#define PROBE_DECODE_READER_IMAGES 4      // headroom so the codec never blocks on the reader

#define probe_log_err(...)  __android_log_print(ANDROID_LOG_ERROR, PROBE_DECODE_TAG, __VA_ARGS__)
#define probe_log_warn(...) __android_log_print(ANDROID_LOG_WARN,  PROBE_DECODE_TAG, __VA_ARGS__)

static int64_t probe_now_us(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return INT64_MAX;
    return (int64_t)ts.tv_sec * 1000000 + (int64_t)ts.tv_nsec / 1000;
}

static uint8_t probe_clip8(int32_t v) {
    if (v < 0) return 0u;
    if (v > 255) return 255u;
    return (uint8_t)v;
}

// BT.601 limited-range (studio swing) YUV -> RGBA, integer approximation.
//   C = Y - 16, D = U - 128, E = V - 128
//   R = (298*C + 409*E + 128) >> 8
//   G = (298*C - 100*D - 208*E + 128) >> 8
//   B = (298*C + 516*D + 128) >> 8
// Plane data is indexed from the crop rectangle origin; chroma is 2x2 subsampled.
// All indices are pre-validated by probe_process_image before this is called.
static void probe_yuv420_to_rgba(
    const uint8_t *y_data, int32_t y_row, int32_t y_pix,
    const uint8_t *u_data, int32_t u_row, int32_t u_pix,
    const uint8_t *v_data, int32_t v_row, int32_t v_pix,
    int32_t crop_w, int32_t crop_h,
    uint8_t *out
) {
    for (int32_t row = 0; row < crop_h; row++) {
        const int32_t cy = row / 2;
        for (int32_t col = 0; col < crop_w; col++) {
            const int32_t cx = col / 2;
            const int32_t Y = y_data[row * y_row + col * y_pix];
            const int32_t U = u_data[cy * u_row + cx * u_pix];
            const int32_t V = v_data[cy * v_row + cx * v_pix];
            const int32_t C = Y - 16;
            const int32_t D = U - 128;
            const int32_t E = V - 128;
            uint8_t *px = out + ((size_t)row * (size_t)crop_w + (size_t)col) * 4u;
            px[0] = probe_clip8((298 * C + 409 * E + 128) >> 8);
            px[1] = probe_clip8((298 * C - 100 * D - 208 * E + 128) >> 8);
            px[2] = probe_clip8((298 * C + 516 * D + 128) >> 8);
            px[3] = 255u;
        }
    }
}

// Validate one acquired AImage and convert it into out (320*180*4 bytes).
// Returns false on any validation failure; logs the reason.
static bool probe_process_image(AImage *image, uint32_t frame_index, int64_t deadline_us, uint8_t *out) {
    int32_t width = 0, height = 0, format = 0;
    if (AImage_getWidth(image, &width) != AMEDIA_OK ||
        AImage_getHeight(image, &height) != AMEDIA_OK ||
        AImage_getFormat(image, &format) != AMEDIA_OK) {
        probe_log_err("frame %u: cannot read image properties", frame_index);
        return false;
    }
    if (format != AIMAGE_FORMAT_YUV_420_888) {
        probe_log_err("frame %u: format %d, expected YUV_420_888 (%d)", frame_index, format, AIMAGE_FORMAT_YUV_420_888);
        return false;
    }
    if (width != PROBE_DECODE_W || height != PROBE_DECODE_H) {
        probe_log_err("frame %u: %dx%d, expected %dx%d", frame_index, width, height, PROBE_DECODE_W, PROBE_DECODE_H);
        return false;
    }

    // PTS check: frame N must carry timestamp N * 100 ms (10 fps fixture).
    int64_t timestamp_ns = 0;
    if (AImage_getTimestamp(image, &timestamp_ns) != AMEDIA_OK) {
        probe_log_err("frame %u: cannot read timestamp", frame_index);
        return false;
    }
    const int64_t expected_ns = (int64_t)frame_index * (int64_t)PROBE_DECODE_FRAME_US * 1000;
    if (timestamp_ns != expected_ns) {
        probe_log_err("frame %u: pts %lld ns, expected %lld ns", frame_index,
            (long long)timestamp_ns, (long long)expected_ns);
        return false;
    }

    AImageCropRect crop;
    if (AImage_getCropRect(image, &crop) != AMEDIA_OK) {
        probe_log_err("frame %u: cannot read crop rect", frame_index);
        return false;
    }
    if (crop.left < 0 || crop.top < 0 || crop.right > width || crop.bottom > height ||
        crop.right <= crop.left || crop.bottom <= crop.top) {
        probe_log_err("frame %u: invalid crop [%d,%d %d,%d] for %dx%d", frame_index,
            crop.left, crop.top, crop.right, crop.bottom, width, height);
        return false;
    }
    // Fixture has no crop offset: plane data is indexed from the crop origin,
    // which must coincide with the image origin for the stride math below.
    if (crop.left != 0 || crop.top != 0) {
        probe_log_err("frame %u: crop origin [%d,%d], expected [0,0]", frame_index,
            crop.left, crop.top);
        return false;
    }
    const int32_t crop_w = crop.right - crop.left;
    const int32_t crop_h = crop.bottom - crop.top;
    if (crop_w != PROBE_DECODE_W || crop_h != PROBE_DECODE_H) {
        probe_log_err("frame %u: crop %dx%d, expected %dx%d", frame_index,
            crop_w, crop_h, PROBE_DECODE_W, PROBE_DECODE_H);
        return false;
    }

    int32_t plane_count = 0;
    if (AImage_getNumberOfPlanes(image, &plane_count) != AMEDIA_OK || plane_count != 3) {
        probe_log_err("frame %u: plane count %d, expected 3", frame_index, plane_count);
        return false;
    }

    // Gather per-plane data, strides, and validate every byte we will touch.
    const uint8_t *plane_data[3] = { NULL, NULL, NULL };
    int32_t row_stride[3] = { 0, 0, 0 };
    int32_t pix_stride[3] = { 0, 0, 0 };
    for (int p = 0; p < 3; p++) {
        uint8_t *data = NULL;
        int data_len = 0;
        if (AImage_getPlaneData(image, p, &data, &data_len) != AMEDIA_OK || data == NULL || data_len <= 0) {
            probe_log_err("frame %u: plane %d data unavailable", frame_index, p);
            return false;
        }
        if (AImage_getPlaneRowStride(image, p, &row_stride[p]) != AMEDIA_OK ||
            AImage_getPlanePixelStride(image, p, &pix_stride[p]) != AMEDIA_OK) {
            probe_log_err("frame %u: plane %d stride unavailable", frame_index, p);
            return false;
        }
        if (row_stride[p] <= 0 || pix_stride[p] <= 0) {
            probe_log_err("frame %u: plane %d bad stride row=%d pix=%d", frame_index, p,
                row_stride[p], pix_stride[p]);
            return false;
        }
        // Luma plane is full-resolution; chroma planes are 2x2 subsampled.
        // Compute the max byte offset accessed for this plane and check bounds.
        const int32_t plane_w = (p == 0) ? crop_w : (crop_w + 1) / 2;
        const int32_t plane_h = (p == 0) ? crop_h : (crop_h + 1) / 2;
        const int64_t max_off = (int64_t)(plane_h - 1) * row_stride[p] +
                                (int64_t)(plane_w - 1) * pix_stride[p];
        if (max_off < 0 || max_off >= (int64_t)data_len) {
            probe_log_err("frame %u: plane %d OOB: max_off=%lld len=%d row=%d pix=%d %dx%d",
                frame_index, p, (long long)max_off, data_len,
                row_stride[p], pix_stride[p], plane_w, plane_h);
            return false;
        }
        plane_data[p] = data;
    }

    if (probe_now_us() >= deadline_us) {
        probe_log_err("frame %u: deadline exceeded before convert", frame_index);
        return false;
    }

    probe_yuv420_to_rgba(
        plane_data[0], row_stride[0], pix_stride[0],
        plane_data[1], row_stride[1], pix_stride[1],
        plane_data[2], row_stride[2], pix_stride[2],
        crop_w, crop_h, out
    );
    return true;
}

// Poll AImageReader for the next image until one arrives or the deadline passes.
static bool probe_acquire_image(AImageReader *reader, int64_t deadline_us, AImage **out) {
    *out = NULL;
    while (probe_now_us() < deadline_us) {
        AImage *image = NULL;
        const media_status_t status = AImageReader_acquireNextImage(reader, &image);
        if (status == AMEDIA_OK && image != NULL) {
            *out = image;
            return true;
        }
        if (status != AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE && status != AMEDIA_ERROR_WOULD_BLOCK) {
            probe_log_err("acquireNextImage failed: %d", (int)status);
            return false;
        }
        const struct timespec nap = { .tv_sec = 0, .tv_nsec = 1000000 }; // 1 ms
        nanosleep(&nap, NULL);
    }
    probe_log_err("timeout waiting for image from reader");
    return false;
}

// Decode the H264 fixture at (fd, offset, length) into rgba (9 * 320 * 180 * 4 bytes).
// The caller retains ownership of fd. Returns true only if all 9 frames decode cleanly.
static bool probe_decode(int fd, off64_t offset, off64_t length, uint8_t *rgba) {
    if (fd < 0 || rgba == NULL || offset < 0 || length <= 0) {
        probe_log_err("invalid args: fd=%d offset=%lld length=%lld rgba=%p",
            fd, (long long)offset, (long long)length, (void *)rgba);
        return false;
    }

    const int64_t start_us = probe_now_us();
    if (start_us == INT64_MAX) return false;
    const int64_t deadline_us = start_us + PROBE_DECODE_BUDGET_US;
    bool ok = false;
    AMediaExtractor *extractor = NULL;
    AMediaFormat *format = NULL;
    AMediaCodec *codec = NULL;
    AImageReader *reader = NULL;
    ANativeWindow *window = NULL;
    bool codec_started = false;

    extractor = AMediaExtractor_new();
    if (extractor == NULL) {
        probe_log_err("AMediaExtractor_new failed");
        goto cleanup;
    }
    if (AMediaExtractor_setDataSourceFd(extractor, fd, offset, length) != AMEDIA_OK) {
        probe_log_err("setDataSourceFd failed (fd=%d off=%lld len=%lld)",
            fd, (long long)offset, (long long)length);
        goto cleanup;
    }
    // The bundled fixture contains exactly one track and no audio.
    if (AMediaExtractor_getTrackCount(extractor) != 1u ||
        (format = AMediaExtractor_getTrackFormat(extractor, 0u)) == NULL) {
        probe_log_err("expected one video track");
        goto cleanup;
    }

    // --- Validate the track format against the known fixture. ---
    {
        const char *mime = NULL;
        int32_t w = 0, h = 0, rotation = 0;
        int64_t duration_us = 0;
        if (!AMediaFormat_getString(format, AMEDIAFORMAT_KEY_MIME, &mime) || mime == NULL ||
            strcmp(mime, "video/avc") != 0) {
            probe_log_err("track mime is %s, expected video/avc", mime != NULL ? mime : "(null)");
            goto cleanup;
        }
        if (!AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_WIDTH, &w) || w != PROBE_DECODE_W ||
            !AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_HEIGHT, &h) || h != PROBE_DECODE_H) {
            probe_log_err("track dimensions %dx%d, expected %dx%d", w, h, PROBE_DECODE_W, PROBE_DECODE_H);
            goto cleanup;
        }
        if (AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_ROTATION, &rotation) && rotation != 0) {
            probe_log_err("track rotation %d, expected 0", rotation);
            goto cleanup;
        }
        if (AMediaFormat_getInt64(format, AMEDIAFORMAT_KEY_DURATION, &duration_us) &&
            duration_us > 0 && duration_us != (int64_t)PROBE_DECODE_FRAMES * PROBE_DECODE_FRAME_US) {
            probe_log_warn("track duration %lld us, expected %d us",
                (long long)duration_us, PROBE_DECODE_FRAMES * PROBE_DECODE_FRAME_US);
        }
        if (AMediaExtractor_selectTrack(extractor, 0u) != AMEDIA_OK) {
            probe_log_err("selectTrack failed");
            goto cleanup;
        }
    }

    // --- AImageReader: YUV_420_888 with CPU_READ_OFTEN usage. ---
    if (AImageReader_newWithUsage(PROBE_DECODE_W, PROBE_DECODE_H, AIMAGE_FORMAT_YUV_420_888,
            AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN, PROBE_DECODE_READER_IMAGES, &reader) != AMEDIA_OK ||
        reader == NULL) {
        probe_log_err("AImageReader_newWithUsage failed");
        goto cleanup;
    }
    if (AImageReader_getWindow(reader, &window) != AMEDIA_OK || window == NULL) {
        probe_log_err("AImageReader_getWindow failed");
        goto cleanup;
    }

    // --- Codec: configure H264 decoder to render into the reader's surface. ---
    codec = AMediaCodec_createDecoderByType("video/avc");
    if (codec == NULL) {
        probe_log_err("createDecoderByType(video/avc) failed");
        goto cleanup;
    }
    if (AMediaCodec_configure(codec, format, window, NULL, 0) != AMEDIA_OK) {
        probe_log_err("AMediaCodec_configure failed");
        goto cleanup;
    }
    if (AMediaCodec_start(codec) != AMEDIA_OK) {
        probe_log_err("AMediaCodec_start failed");
        goto cleanup;
    }
    codec_started = true;

    // --- Decode loop: feed samples, drain frames, convert each into rgba. ---
    {
        uint32_t frames_done = 0;
        bool input_eos = false;
        bool output_eos = false;

        while (frames_done < PROBE_DECODE_FRAMES && !output_eos) {
            if (probe_now_us() >= deadline_us) {
                probe_log_err("deadline exceeded at frame %u/%u", frames_done, PROBE_DECODE_FRAMES);
                goto cleanup;
            }

            // Feed one input sample if the codec has a free input buffer.
            if (!input_eos) {
                const ssize_t in_idx = AMediaCodec_dequeueInputBuffer(codec, PROBE_DECODE_POLL_US);
                if (in_idx < 0 && in_idx != AMEDIACODEC_INFO_TRY_AGAIN_LATER) {
                    probe_log_err("dequeueInputBuffer failed: %zd", in_idx);
                    goto cleanup;
                }
                if (in_idx >= 0) {
                    size_t buf_size = 0;
                    uint8_t *buf = AMediaCodec_getInputBuffer(codec, (size_t)in_idx, &buf_size);
                    if (buf == NULL || buf_size == 0) {
                        probe_log_err("getInputBuffer(%zd) returned NULL/0", in_idx);
                        goto cleanup;
                    }
                    const ssize_t sample_size = AMediaExtractor_readSampleData(extractor, buf, buf_size);
                    if (sample_size < 0) {
                        if (AMediaCodec_queueInputBuffer(codec, (size_t)in_idx, 0, 0, 0,
                                AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) != AMEDIA_OK) {
                            probe_log_err("queueInputBuffer(EOS) failed");
                            goto cleanup;
                        }
                        input_eos = true;
                    } else {
                        if ((size_t)sample_size > buf_size) {
                            probe_log_err("sample size %zd exceeds buffer %zu", sample_size, buf_size);
                            goto cleanup;
                        }
                        const int64_t sample_pts = AMediaExtractor_getSampleTime(extractor);
                        if (sample_pts < 0) {
                            probe_log_err("negative sample pts %lld", (long long)sample_pts);
                            goto cleanup;
                        }
                        if (AMediaCodec_queueInputBuffer(codec, (size_t)in_idx, 0,
                                (size_t)sample_size, (uint64_t)sample_pts, 0) != AMEDIA_OK) {
                            probe_log_err("queueInputBuffer(size=%zd) failed", sample_size);
                            goto cleanup;
                        }
                        AMediaExtractor_advance(extractor);
                    }
                }
            }

            // Drain one output buffer.
            AMediaCodecBufferInfo info;
            memset(&info, 0, sizeof(info));
            const ssize_t out_idx = AMediaCodec_dequeueOutputBuffer(codec, &info, PROBE_DECODE_POLL_US);
            if (out_idx == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
                AMediaFormat *of = AMediaCodec_getOutputFormat(codec);
                if (of != NULL) {
                    int32_t w = 0, h = 0;
                    if (AMediaFormat_getInt32(of, AMEDIAFORMAT_KEY_WIDTH, &w) &&
                        AMediaFormat_getInt32(of, AMEDIAFORMAT_KEY_HEIGHT, &h) &&
                        (w != PROBE_DECODE_W || h != PROBE_DECODE_H)) {
                        probe_log_err("output format changed to %dx%d, expected %dx%d",
                            w, h, PROBE_DECODE_W, PROBE_DECODE_H);
                        AMediaFormat_delete(of);
                        goto cleanup;
                    }
                    AMediaFormat_delete(of);
                }
                continue;
            }
            if (out_idx == AMEDIACODEC_INFO_TRY_AGAIN_LATER ||
                out_idx == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) {
                continue;
            }
            if (out_idx < 0) {
                probe_log_err("dequeueOutputBuffer failed: %zd", out_idx);
                goto cleanup;
            }

            if ((info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) != 0 && info.size == 0) {
                AMediaCodec_releaseOutputBuffer(codec, (size_t)out_idx, false);
                output_eos = true;
                continue;
            }
            if ((info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG) != 0) {
                AMediaCodec_releaseOutputBuffer(codec, (size_t)out_idx, false);
                continue;
            }

            // Regular frame: render to the reader's surface, then acquire and convert.
            if (AMediaCodec_releaseOutputBuffer(codec, (size_t)out_idx, true) != AMEDIA_OK) {
                probe_log_err("releaseOutputBuffer(%zd, render) failed", out_idx);
                goto cleanup;
            }
            AImage *image = NULL;
            if (!probe_acquire_image(reader, deadline_us, &image)) {
                goto cleanup;
            }
            uint8_t *frame_dst = rgba + (size_t)frames_done * PROBE_DECODE_FRAME_BYTES;
            const bool converted = probe_process_image(image, frames_done, deadline_us, frame_dst);
            AImage_delete(image);
            if (!converted) {
                goto cleanup;
            }
            frames_done++;
        }

        if (frames_done != PROBE_DECODE_FRAMES) {
            probe_log_err("decoded %u/%u frames before EOS", frames_done, PROBE_DECODE_FRAMES);
            goto cleanup;
        }
        ok = true;
    }

cleanup:
    if (codec_started && codec != NULL) AMediaCodec_stop(codec);
    if (codec != NULL) AMediaCodec_delete(codec);
    if (reader != NULL) AImageReader_delete(reader); // also releases window
    if (format != NULL) AMediaFormat_delete(format);
    if (extractor != NULL) AMediaExtractor_delete(extractor);
    // fd is caller-owned: never closed here.
    return ok;
}
