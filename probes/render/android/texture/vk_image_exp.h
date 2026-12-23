// Self-contained Vulkan 1.1 RGBA image experiment spliced into build output only.
// Fetches cover (id 1, 144x144) and video frames (ids 2..10, 320x180) via Blood
// callback vehicoule_texels() in blood_vk_create (outside Blood execution: zero
// FFI reentry), drawing in band order with rounded clipping before text.
#pragma once

#include "image_shaders_spv.h"

extern uint64_t vehicoule_texels(uint32_t id, uint8_t *dst, size_t cap);

#define BLOOD_VK_IMG_SLOTS     2u
#define BLOOD_VK_IMG_MAX_INSTS 256u
#define BLOOD_VK_IMG_STAGING   (144u * 144u * 4u + 9u * 320u * 180u * 4u)

typedef struct BloodVkImageExpVk { BloodVkTextVk base; PFN_vkCmdDraw CmdDraw; } BloodVkImageExpVk;
typedef struct BloodVkImageExpPrep {
    uint32_t total_imgs, band_counts[BLOOD_VK_TEXT_BUCKETS], band_offsets[BLOOD_VK_TEXT_BUCKETS];
    bool cover_upload;
    uint32_t video_upload; // One-based source index, zero means unchanged.
} BloodVkImageExpPrep;
typedef struct VkImageGpu { float rect[4], uv[4], tint[4], clip[4], clip_radii[4]; } VkImageGpu;
static_assert(sizeof(VkImageGpu) == 80u, "VkImageGpu stride must be 80 bytes");

typedef struct ImBuf { VkBuffer buf; VkDeviceMemory mem; void *mapped; } ImBuf;
typedef struct ImSlot { VkImage img; VkDeviceMemory mem; VkImageView view; VkDescriptorSet desc; uint32_t w, h, staging_off; bool ready; } ImSlot;
typedef struct ImSpec { uint32_t id, w, h, bytes, staging_off; } ImSpec;
static const ImSpec k_im_specs[BLOOD_VK_IMG_SLOTS] = {
    { 1u, 144u, 144u, 144u * 144u * 4u, 0u },
    { 2u, 320u, 180u, 320u * 180u * 4u, 144u * 144u * 4u },
};

struct BloodVkImageExp {
    BloodVkImageExpVk vk;
    VkSampler sampler;
    VkDescriptorSetLayout dsl;
    VkDescriptorPool dpool;
    VkPipelineLayout layout;
    VkPipeline pipeline;
    ImBuf staging, vbs[BLOOD_VK_TEXT_FRAMES];
    uint8_t tex_slots[BLOOD_VK_TEXT_FRAMES][BLOOD_VK_IMG_MAX_INSTS];
    ImSlot slots[BLOOD_VK_IMG_SLOTS];
    ImageInst scratch[BLOOD_VK_IMG_MAX_INSTS];
    bool cover_uploaded;
    uint32_t video_sample;
};
static void im_note_lost(VkResult rc, bool *lost) { if (rc == VK_ERROR_DEVICE_LOST && lost != NULL) *lost = true; }
static uint32_t im_find_mem(const VkPhysicalDeviceMemoryProperties *mp, uint32_t bits,
    VkMemoryPropertyFlags req, VkMemoryPropertyFlags pref) {
    uint32_t n = mp->memoryTypeCount < VK_MAX_MEMORY_TYPES ? mp->memoryTypeCount : VK_MAX_MEMORY_TYPES, fb = UINT32_MAX;
    for (uint32_t i = 0u; i < n; i++) {
        if ((bits & (1u << i)) == 0u) continue;
        VkMemoryPropertyFlags f = mp->memoryTypes[i].propertyFlags;
        if ((f & (req | pref)) == (req | pref)) return i;
        if (fb == UINT32_MAX && (f & req) == req) fb = i;
    }
    return fb;
}
static void im_destroy_buf(const BloodVkTextVk *vk, ImBuf *b) {
    if (b->mapped != NULL) vk->UnmapMemory(vk->device, b->mem);
    if (b->buf != VK_NULL_HANDLE) vk->DestroyBuffer(vk->device, b->buf, NULL);
    if (b->mem != VK_NULL_HANDLE) vk->FreeMemory(vk->device, b->mem, NULL);
    *b = (ImBuf){0};
}
static bool im_create_buf(const BloodVkTextVk *vk, VkDeviceSize sz, VkBufferUsageFlags usage, ImBuf *out, bool *lost) {
    const VkBufferCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = sz, .usage = usage, .sharingMode = VK_SHARING_MODE_EXCLUSIVE };
    VkBuffer buf = VK_NULL_HANDLE; VkDeviceMemory mem = VK_NULL_HANDLE; void *mapped = NULL;
    VkResult rc = vk->CreateBuffer(vk->device, &ci, NULL, &buf);
    if (rc != VK_SUCCESS) { im_note_lost(rc, lost); return false; }
    VkMemoryRequirements req; vk->GetBufferMemoryRequirements(vk->device, buf, &req);
    uint32_t mt = im_find_mem(&vk->mem_props, req.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0u);
    if (mt == UINT32_MAX) { vk->DestroyBuffer(vk->device, buf, NULL); return false; }
    const VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = mt };
    if ((rc = vk->AllocateMemory(vk->device, &mai, NULL, &mem)) != VK_SUCCESS) {
        im_note_lost(rc, lost);
        vk->DestroyBuffer(vk->device, buf, NULL);
        return false;
    }
    if ((rc = vk->BindBufferMemory(vk->device, buf, mem, 0u)) != VK_SUCCESS ||
        (rc = vk->MapMemory(vk->device, mem, 0u, sz, 0u, &mapped)) != VK_SUCCESS || mapped == NULL) {
        im_note_lost(rc, lost);
        vk->DestroyBuffer(vk->device, buf, NULL);
        vk->FreeMemory(vk->device, mem, NULL);
        return false;
    }
    *out = (ImBuf){ buf, mem, mapped };
    return true;
}
static bool im_create_slot(BloodVkImageExp *im, uint32_t idx, bool *lost) {
    const BloodVkTextVk *vk = &im->vk.base;
    const ImSpec *sp = &k_im_specs[idx];
    const VkImageCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_SRGB,
        .extent = { sp->w, sp->h, 1u }, .mipLevels = 1u, .arrayLayers = 1u, .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VkImage img = VK_NULL_HANDLE; VkDeviceMemory mem = VK_NULL_HANDLE; VkImageView view = VK_NULL_HANDLE; VkDescriptorSet desc = VK_NULL_HANDLE;
    VkResult rc = vk->CreateImage(vk->device, &ici, NULL, &img);
    if (rc != VK_SUCCESS) { im_note_lost(rc, lost); return false; }
    VkMemoryRequirements req; vk->GetImageMemoryRequirements(vk->device, img, &req);
    uint32_t mt = im_find_mem(&vk->mem_props, req.memoryTypeBits, 0u, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (mt == UINT32_MAX) { vk->DestroyImage(vk->device, img, NULL); return false; }
    const VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size, .memoryTypeIndex = mt };
    if ((rc = vk->AllocateMemory(vk->device, &mai, NULL, &mem)) != VK_SUCCESS) {
        im_note_lost(rc, lost);
        vk->DestroyImage(vk->device, img, NULL);
        return false;
    }
    if ((rc = vk->BindImageMemory(vk->device, img, mem, 0u)) != VK_SUCCESS) {
        im_note_lost(rc, lost);
        vk->DestroyImage(vk->device, img, NULL);
        vk->FreeMemory(vk->device, mem, NULL);
        return false;
    }
    const VkImageViewCreateInfo vci = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = img, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_SRGB, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0u, 1u, 0u, 1u } };
    const VkDescriptorSetAllocateInfo dai = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = im->dpool, .descriptorSetCount = 1u, .pSetLayouts = &im->dsl };
    if ((rc = vk->CreateImageView(vk->device, &vci, NULL, &view)) != VK_SUCCESS) {
        im_note_lost(rc, lost);
        vk->DestroyImage(vk->device, img, NULL);
        vk->FreeMemory(vk->device, mem, NULL);
        return false;
    }
    if ((rc = vk->AllocateDescriptorSets(vk->device, &dai, &desc)) != VK_SUCCESS) {
        im_note_lost(rc, lost);
        if (view != VK_NULL_HANDLE) vk->DestroyImageView(vk->device, view, NULL);
        vk->DestroyImage(vk->device, img, NULL);
        vk->FreeMemory(vk->device, mem, NULL);
        return false;
    }
    const VkDescriptorImageInfo dii = { im->sampler, view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
    const VkWriteDescriptorSet wds = { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = desc, .dstBinding = 0u, .descriptorCount = 1u, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &dii };
    vk->UpdateDescriptorSets(vk->device, 1u, &wds, 0u, NULL);
    im->slots[idx] = (ImSlot){ img, mem, view, desc, sp->w, sp->h, sp->staging_off, false };
    return true;
}
static bool blood_vk_image_exp_rebuild_pipeline(BloodVkImageExp *im, VkRenderPass rp, bool *lost) {
    if (lost != NULL) *lost = false;
    if (im == NULL) return false;
    const BloodVkTextVk *vk = &im->vk.base;
    if (im->pipeline != VK_NULL_HANDLE) { vk->DestroyPipeline(vk->device, im->pipeline, NULL); im->pipeline = VK_NULL_HANDLE; }
    if (rp == VK_NULL_HANDLE || im->layout == VK_NULL_HANDLE) return false;
    const VkShaderModuleCreateInfo vci = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof(k_blood_android_image_vert_spv), .pCode = k_blood_android_image_vert_spv };
    const VkShaderModuleCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof(k_blood_android_image_frag_spv), .pCode = k_blood_android_image_frag_spv };
    VkShaderModule vert = VK_NULL_HANDLE, frag = VK_NULL_HANDLE;
    VkResult rc = vk->CreateShaderModule(vk->device, &vci, NULL, &vert);
    if (rc != VK_SUCCESS) { im_note_lost(rc, lost); return false; }
    if ((rc = vk->CreateShaderModule(vk->device, &fci, NULL, &frag)) != VK_SUCCESS) { im_note_lost(rc, lost); vk->DestroyShaderModule(vk->device, vert, NULL); return false; }
    const VkPipelineShaderStageCreateInfo stages[2] = {
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vert, .pName = "main" },
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = frag, .pName = "main" },
    };
    const VkVertexInputBindingDescription bind = { 0u, sizeof(VkImageGpu), VK_VERTEX_INPUT_RATE_INSTANCE };
    const VkVertexInputAttributeDescription attrs[5] = {
        { 0u, 0u, VK_FORMAT_R32G32B32A32_SFLOAT, (uint32_t)offsetof(VkImageGpu, rect) }, { 1u, 0u, VK_FORMAT_R32G32B32A32_SFLOAT, (uint32_t)offsetof(VkImageGpu, uv) },
        { 2u, 0u, VK_FORMAT_R32G32B32A32_SFLOAT, (uint32_t)offsetof(VkImageGpu, tint) }, { 3u, 0u, VK_FORMAT_R32G32B32A32_SFLOAT, (uint32_t)offsetof(VkImageGpu, clip) },
        { 4u, 0u, VK_FORMAT_R32G32B32A32_SFLOAT, (uint32_t)offsetof(VkImageGpu, clip_radii) },
    };
    const VkDynamicState dyn_s[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
    const VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO, .vertexBindingDescriptionCount = 1u, .pVertexBindingDescriptions = &bind, .vertexAttributeDescriptionCount = 5u, .pVertexAttributeDescriptions = attrs };
    const VkPipelineInputAssemblyStateCreateInfo ia = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
    const VkPipelineViewportStateCreateInfo vp = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1u, .scissorCount = 1u };
    const VkPipelineDynamicStateCreateInfo dyn = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, .dynamicStateCount = 2u, .pDynamicStates = dyn_s };
    const VkPipelineRasterizationStateCreateInfo rast = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .polygonMode = VK_POLYGON_MODE_FILL, .cullMode = VK_CULL_MODE_NONE, .frontFace = VK_FRONT_FACE_CLOCKWISE, .lineWidth = 1.0f };
    const VkPipelineMultisampleStateCreateInfo ms = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
    const VkPipelineColorBlendAttachmentState batt = { .blendEnable = VK_TRUE, .srcColorBlendFactor = VK_BLEND_FACTOR_ONE, .dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA, .colorBlendOp = VK_BLEND_OP_ADD, .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE, .dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA, .alphaBlendOp = VK_BLEND_OP_ADD, .colorWriteMask = 0xFu };
    const VkPipelineColorBlendStateCreateInfo blend = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1u, .pAttachments = &batt };
    const VkGraphicsPipelineCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2u, .pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vp, .pRasterizationState = &rast, .pMultisampleState = &ms, .pColorBlendState = &blend, .pDynamicState = &dyn, .layout = im->layout, .renderPass = rp };
    VkPipeline pipe = VK_NULL_HANDLE;
    rc = vk->CreateGraphicsPipelines(vk->device, VK_NULL_HANDLE, 1u, &ci, NULL, &pipe);
    vk->DestroyShaderModule(vk->device, frag, NULL); vk->DestroyShaderModule(vk->device, vert, NULL);
    if (rc != VK_SUCCESS) { im_note_lost(rc, lost); return false; }
    im->pipeline = pipe;
    return true;
}
static void blood_vk_image_exp_destroy(BloodVkImageExp *im, bool safe_gpu) {
    if (im == NULL) return;
    if (safe_gpu) {
        const BloodVkTextVk *vk = &im->vk.base;
        if (im->pipeline != VK_NULL_HANDLE) vk->DestroyPipeline(vk->device, im->pipeline, NULL);
        if (im->layout != VK_NULL_HANDLE) vk->DestroyPipelineLayout(vk->device, im->layout, NULL);
        if (im->dpool != VK_NULL_HANDLE) vk->DestroyDescriptorPool(vk->device, im->dpool, NULL);
        if (im->dsl != VK_NULL_HANDLE) vk->DestroyDescriptorSetLayout(vk->device, im->dsl, NULL);
        if (im->sampler != VK_NULL_HANDLE) vk->DestroySampler(vk->device, im->sampler, NULL);
        for (uint32_t i = 0u; i < BLOOD_VK_IMG_SLOTS; i++) {
            if (im->slots[i].view != VK_NULL_HANDLE) vk->DestroyImageView(vk->device, im->slots[i].view, NULL);
            if (im->slots[i].img != VK_NULL_HANDLE) vk->DestroyImage(vk->device, im->slots[i].img, NULL);
            if (im->slots[i].mem != VK_NULL_HANDLE) vk->FreeMemory(vk->device, im->slots[i].mem, NULL);
        }
        im_destroy_buf(vk, &im->staging);
        for (uint32_t i = 0u; i < BLOOD_VK_TEXT_FRAMES; i++) im_destroy_buf(vk, &im->vbs[i]);
    }
    free(im);
}
static BloodVkImageExp *blood_vk_image_exp_create(const BloodVkImageExpVk *vk, VkRenderPass rp, bool *lost) {
    if (lost != NULL) *lost = false;
    if (vk == NULL || vk->base.device == VK_NULL_HANDLE) return NULL;
    void *raw = NULL;
    size_t align = _Alignof(BloodVkImageExp) < sizeof(void *) ? sizeof(void *) : _Alignof(BloodVkImageExp);
    if (posix_memalign(&raw, align, sizeof(BloodVkImageExp)) != 0 || raw == NULL) return NULL;
    BloodVkImageExp *im = (BloodVkImageExp *)raw;
    memset(im, 0, sizeof(*im));
    im->vk = *vk;
    const BloodVkTextVk *tvk = &im->vk.base;
    if (!im_create_buf(tvk, BLOOD_VK_IMG_STAGING, VK_BUFFER_USAGE_TRANSFER_SRC_BIT, &im->staging, lost)) goto fail;
    const VkSamplerCreateInfo sci = { .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .magFilter = VK_FILTER_LINEAR, .minFilter = VK_FILTER_LINEAR, .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST, .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE };
    const VkDescriptorSetLayoutBinding dsb = { 0u, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1u, VK_SHADER_STAGE_FRAGMENT_BIT, NULL };
    const VkDescriptorSetLayoutCreateInfo dsl_ci = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1u, .pBindings = &dsb };
    const VkDescriptorPoolSize dps = { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, BLOOD_VK_IMG_SLOTS };
    const VkDescriptorPoolCreateInfo dp_ci = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = BLOOD_VK_IMG_SLOTS, .poolSizeCount = 1u, .pPoolSizes = &dps };
    const VkPushConstantRange pcr = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, sizeof(BloodVkTextPush) };
    VkSampler smp = VK_NULL_HANDLE; VkDescriptorSetLayout dsl = VK_NULL_HANDLE; VkDescriptorPool dp = VK_NULL_HANDLE; VkPipelineLayout pl = VK_NULL_HANDLE; VkResult rc;
    if ((rc = tvk->CreateSampler(tvk->device, &sci, NULL, &smp)) != VK_SUCCESS) { im_note_lost(rc, lost); goto fail; }
    im->sampler = smp;
    if ((rc = tvk->CreateDescriptorSetLayout(tvk->device, &dsl_ci, NULL, &dsl)) != VK_SUCCESS) { im_note_lost(rc, lost); goto fail; }
    im->dsl = dsl;
    if ((rc = tvk->CreateDescriptorPool(tvk->device, &dp_ci, NULL, &dp)) != VK_SUCCESS) { im_note_lost(rc, lost); goto fail; }
    im->dpool = dp;
    const VkPipelineLayoutCreateInfo pl_ci = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1u, .pSetLayouts = &im->dsl, .pushConstantRangeCount = 1u, .pPushConstantRanges = &pcr };
    if ((rc = tvk->CreatePipelineLayout(tvk->device, &pl_ci, NULL, &pl)) != VK_SUCCESS) { im_note_lost(rc, lost); goto fail; }
    im->layout = pl;
    for (uint32_t i = 0u; i < BLOOD_VK_TEXT_FRAMES; i++) {
        if (!im_create_buf(tvk, (VkDeviceSize)BLOOD_VK_IMG_MAX_INSTS * sizeof(VkImageGpu), VK_BUFFER_USAGE_VERTEX_BUFFER_BIT, &im->vbs[i], lost)) goto fail;
    }
    uint8_t *dst_base = (uint8_t *)im->staging.mapped;
    for (uint32_t i = 0u; i < BLOOD_VK_IMG_SLOTS; i++) {
        const ImSpec *sp = &k_im_specs[i];
        // Written once, before queue submission. No CPU/GPU staging reuse race.
        uint32_t count = i == 0u ? 1u : 9u;
#if PROBE_VIDEO
        // The native host supplies the asset after renderer creation.
        if (i == 1u) count = 0u;
#endif
        for (uint32_t j = 0u; j < count; ++j) {
            uint8_t *dst = dst_base + sp->staging_off + j * sp->bytes;
            if (vehicoule_texels(sp->id + j, NULL, 0u) != sp->bytes ||
                vehicoule_texels(sp->id + j, dst, sp->bytes) != sp->bytes) goto fail;
        }
        if (!im_create_slot(im, i, lost)) { if (lost != NULL && *lost) goto fail; continue; }
        im->slots[i].ready = count > 0u;
    }
    if (rp != VK_NULL_HANDLE && !blood_vk_image_exp_rebuild_pipeline(im, rp, lost)) goto fail;
    return im;
fail:
    blood_vk_image_exp_destroy(im, true);
    return NULL;
}
static void blood_vk_image_exp_prepare(BloodVkImageExp *im, uint32_t frame_idx,
    const ImageInst *images, uint32_t nm, const ClipRect *clips, uint32_t fb_cn, BloodVkImageExpPrep *out) {
    static const float k_hidden[4] = { -1.0f, -1.0f, 0.0f, 0.0f };
    if (out == NULL) return;
    memset(out, 0, sizeof(*out));
    if (im == NULL || im->pipeline == VK_NULL_HANDLE || frame_idx >= BLOOD_VK_TEXT_FRAMES) return;
    out->cover_upload = im->slots[0].ready && !im->cover_uploaded;
    if (images == NULL || nm == 0u) return;
    uint32_t cap = nm > BLOOD_VK_IMG_MAX_INSTS ? BLOOD_VK_IMG_MAX_INSTS : nm, base_n = 0u, ov_n = 0u, out_n = 0u;
    ui_partition_images_banded(images, nm, fb_cn, im->scratch, cap, &base_n, NULL, NULL, &ov_n, NULL, NULL);
    VkImageGpu *dst = (VkImageGpu *)im->vbs[frame_idx].mapped;
    for (uint32_t i = 0u; i < base_n + ov_n; i++) {
        const ImageInst *src = &im->scratch[i];
        float rect[4], uv[4], clip[4], cr[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
        memcpy(rect, &src->rect, sizeof(rect)); memcpy(uv, &src->uv, sizeof(uv));
        if (!vk_finite4(rect) || !vk_finite4(uv)) continue;
        uint32_t slot = UINT32_MAX;
        if (src->image == 1u) slot = 0u;
        else if ((src->image & UI_IMAGE_EXTERNAL) != 0u) {
            uint32_t sample = src->image & ~UI_IMAGE_EXTERNAL;
            if (sample == 0u || sample > 9u || !im->slots[1].ready) continue;
            slot = 1u;
            if (sample != im->video_sample) out->video_upload = sample;
        }
        if (slot >= BLOOD_VK_IMG_SLOTS || !im->slots[slot].ready) continue;
        uint32_t flags = src->flags;
        if ((flags & UI_FLAG_CLIP_INDEX) != 0u) {
            uint32_t ci = flags >> 16u;
            if (clips != NULL && ci < fb_cn) {
                memcpy(clip, &clips[ci].rect, sizeof(clip));
                bool z = clip[0] == 0.0f && clip[1] == 0.0f && clip[2] == 0.0f && clip[3] == 0.0f;
                if (!z && (!vk_finite4(clip) || !(clip[2] > 0.0f && clip[3] > 0.0f))) memcpy(clip, k_hidden, sizeof(clip));
                else if (!z) { float rr[4]; memcpy(rr, &clips[ci].radii, sizeof(rr)); for (uint32_t k = 0u; k < 4u; k++) cr[k] = (isfinite(rr[k]) && rr[k] > 0.0f) ? rr[k] : 0.0f; }
            } else memcpy(clip, k_hidden, sizeof(clip));
        } else { memcpy(clip, &src->clip, sizeof(clip)); if (!vk_finite4(clip)) memcpy(clip, k_hidden, sizeof(clip)); }
        VkImageGpu *g = &dst[out_n];
        memcpy(g->rect, rect, sizeof(rect)); memcpy(g->uv, uv, sizeof(uv));
        vk_unpack_f16x4(g->tint, &src->tint);
        memcpy(g->clip, clip, sizeof(clip)); memcpy(g->clip_radii, cr, sizeof(cr));
        im->tex_slots[frame_idx][out_n] = (uint8_t)slot;
        uint32_t bucket = ((flags & UI_FLAG_OVERLAY) != 0u ? 256u : 0u) | ui_draw_band(flags);
        if (out->band_counts[bucket] == 0u) out->band_offsets[bucket] = out_n;
        out->band_counts[bucket]++; out_n++;
    }
    out->total_imgs = out_n;
}
static void blood_vk_image_exp_record_upload(const BloodVkImageExp *im, VkCommandBuffer cmd, const BloodVkImageExpPrep *prep) {
    if (im == NULL || cmd == VK_NULL_HANDLE || im->staging.buf == VK_NULL_HANDLE) return;
    const BloodVkTextVk *vk = &im->vk.base;
    for (uint32_t i = 0u; i < BLOOD_VK_IMG_SLOTS; i++) {
        const ImSlot *sl = &im->slots[i];
        if (i == 0u ? !prep->cover_upload : !prep->video_upload) continue;
        VkDeviceSize offset = sl->staging_off;
        if (i == 1u) offset += (prep->video_upload - 1u) * k_im_specs[1].bytes;
        VkImageMemoryBarrier bar = { .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = sl->img, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0u, 1u, 0u, 1u } };
        // Serialize an overwrite after prior fragment reads on the same queue.
        VkPipelineStageFlags src_stage = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
        if (i == 1u && im->video_sample != 0u) {
            bar.oldLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
            bar.srcAccessMask = VK_ACCESS_SHADER_READ_BIT;
            src_stage = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
        }
        vk->CmdPipelineBarrier(cmd, src_stage, VK_PIPELINE_STAGE_TRANSFER_BIT, 0u, 0u, NULL, 0u, NULL, 1u, &bar);
        const VkBufferImageCopy reg = { .bufferOffset = offset, .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0u, 0u, 1u }, .imageExtent = { sl->w, sl->h, 1u } };
        vk->CmdCopyBufferToImage(cmd, im->staging.buf, sl->img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &reg);
        bar.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT; bar.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
        bar.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL; bar.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        vk->CmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0u, 0u, NULL, 0u, NULL, 1u, &bar);
    }
}
static void blood_vk_image_exp_draw_band(const BloodVkImageExp *im, VkCommandBuffer cmd, uint32_t frame_idx,
    const BloodVkTextPush *pc, const BloodVkImageExpPrep *prep, uint32_t bucket) {
    if (im == NULL || im->pipeline == VK_NULL_HANDLE || prep->band_counts[bucket] == 0u) return;
    const BloodVkTextVk *vk = &im->vk.base;
    const VkDeviceSize off = 0u;
    vk->CmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, im->pipeline);
    vk->CmdPushConstants(cmd, im->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, sizeof(*pc), pc);
    vk->CmdBindVertexBuffers(cmd, 0u, 1u, &im->vbs[frame_idx].buf, &off);
    uint32_t start = prep->band_offsets[bucket], end = start + prep->band_counts[bucket];
    for (uint32_t i = start; i < end; ) {
        uint8_t s = im->tex_slots[frame_idx][i]; uint32_t j = i + 1u;
        while (j < end && im->tex_slots[frame_idx][j] == s) j++;
        vk->CmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, im->layout, 0u, 1u, &im->slots[s].desc, 0u, NULL);
        im->vk.CmdDraw(cmd, 6u, j - i, 0u, i);
        i = j;
    }
}
static void blood_vk_image_exp_commit_submit(BloodVkImageExp *im, const BloodVkImageExpPrep *prep) {
    if (im == NULL || prep == NULL) return;
    if (prep->cover_upload) im->cover_uploaded = true;
    if (prep->video_upload) {
        im->video_sample = prep->video_upload;
        __android_log_print(ANDROID_LOG_DEBUG, "VehicouleProbe", "submitted sample %u", im->video_sample);
    }
}

#if PROBE_VIDEO
#include <android/asset_manager.h>
#include <unistd.h>
#include "decode.h"

// Debug-only predecode. Do not retain activity resources or submit a partial clip.
void probe_load_clip(BloodAndroidRenderer *r, AAssetManager *assets) {
    BloodVkImageExp *im = r->img_pass;
    if (im == NULL || im->slots[1].img == VK_NULL_HANDLE) return;
    AAsset *clip = assets ? AAssetManager_open(assets, "sea.mp4", AASSET_MODE_RANDOM) : NULL;
    off64_t start = 0, length = 0;
    int fd = clip ? AAsset_openFileDescriptor64(clip, &start, &length) : -1;
    uint8_t *frames = (uint8_t *)im->staging.mapped + k_im_specs[1].staging_off;
    bool ok = fd >= 0 && probe_decode(fd, start, length, frames);
    if (fd >= 0) close(fd);
    if (clip) AAsset_close(clip);
    // Each decoded image must contain the bright disc at its expected position.
    for (unsigned i = 0; ok && i < 9u; ++i) {
        const uint8_t *row = frames + i * k_im_specs[1].bytes + 69u * 320u * 4u;
        const unsigned x = 96u + i * 16u;
        // Two bright interior samples and dark neighbors reject a one-frame shift.
        ok = row[(x - 12u) * 4u + 1u] > 190u && row[(x + 12u) * 4u + 1u] > 190u &&
             row[(x - 32u) * 4u + 1u] < 170u && row[(x + 32u) * 4u + 1u] < 170u;
    }
    im->slots[1].ready = ok;
    __android_log_print(ok ? ANDROID_LOG_DEBUG : ANDROID_LOG_ERROR, "VehicouleProbe",
        "%s", ok ? "verified nine decoded frames" : "clip decode or pixels failed");
}
#endif
