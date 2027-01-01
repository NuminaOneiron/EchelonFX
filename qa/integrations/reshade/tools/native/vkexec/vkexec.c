/*
 * vkexec — headless Vulkan execution host for ReShade FX entry points
 * (round 9; tier 3, mandate requirement 5/7).
 *
 * Executes a compiled SPIR-V module pair (vertex+fragment) or a compute
 * module against a real Vulkan implementation (CPU ICDs such as Mesa
 * lavapipe/llvmpipe count — this is real Vulkan execution, not API
 * emulation). Produces deterministic pixel statistics of the rendered
 * attachment or storage image so the driver can assert "executes, not
 * NaN, not all black" without inventing any verdict.
 *
 * Design contract with scripts/runtime-gpu.ts (the TS driver does all
 * reflection and planning; this binary stays dumb and argv-driven):
 *
 *   vkexec self-check
 *       Prints a JSON capability object; exit 0 = a device was found.
 *
 *   vkexec run  --vs M.spv --evs NAME --ps M.spv --eps NAME
 *               --w W --h H [--frames N] [--rtw W2 --rth H2]
 *               --rtformat FMT [--rt WxH:FMT ...]
 *               [--ubosize BYTES --ubo FILE]
 *               [--tex SET:BINDING=FILE:WxH[:D]:FMT[:linear|point] ...]
 *               [--sto SET:BINDING=WxH:FMT ...]
 *               [--stats OUT.json] [--dump FILE ...] [--timestamps]
 *
 *   vkexec compute --cs M.spv --ecs NAME --gx X --gy Y --gz Z
 *               ... same texture/ubo/stats options, including [--timestamps]
 *
 * SPIR-V contract (ReShade 6.8 FXC `--spirv --vulkan-semantics` backend,
 * one entry point per module):
 *   set 0 binding 0  = uniform cbuffer (std140-style Block)
 *   set 1 binding N  = combined image samplers (2D and supported sampled
 *                      3D images, deduped per texture unit by the compiler)
 *   set 2 binding N  = storage images (compute writes)
 *
 * Exit codes: 0 = ran + stats written; 2 = usage; 3 = unsupported
 * feature (clean decline, message on stderr); 4 = no Vulkan device;
 * 5 = runtime failure.
 */

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <vulkan/vulkan.h>

#define MAX_SET1 64
#define MAX_SET2 8
#define MAX_RT 8

static const char *g_prog = "vkexec";
static int g_validComps = 4; /* stats mask: channels >= this are undefined-by-spec */

/* ------------------------------------------------------------------ */
/* small utils                                                         */

static void die(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", g_prog);
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    exit(code);
}

static void *xmalloc(size_t n) {
    void *p = malloc(n ? n : 1);
    if (!p) die(5, "out of host memory (%zu bytes)", n);
    return p;
}

static char *xstrdup(const char *s) {
    char *d = xmalloc(strlen(s) + 1);
    strcpy(d, s);
    return d;
}

#define VKCHECK(call)                                                       \
    do {                                                                    \
        VkResult _r = (call);                                               \
        if (_r != VK_SUCCESS) die(5, "%s failed: VkResult %d", #call, (int)_r); \
    } while (0)

/* ------------------------------------------------------------------ */
/* formats                                                             */

/* component kind drives the stats decoder (battle-tested round 9: reading
 * UNORM16 data as float16 bit patterns fabricated NaN flags) */
enum CompKind { CK_UNORM8, CK_UNORM16, CK_FLOAT16, CK_FLOAT32, CK_UINT32, CK_SINT32 };

struct FmtInfo {
    const char *name;
    VkFormat vk;
    int cpp;   /* bytes per pixel */
    int comps; /* components */
    enum CompKind kind;
};

static const struct FmtInfo FMTS[] = {
    { "rgba8",   VK_FORMAT_R8G8B8A8_UNORM,       4,  4, CK_UNORM8  },
    { "rgba16",  VK_FORMAT_R16G16B16A16_UNORM,   8,  4, CK_UNORM16 },
    { "rgba16f", VK_FORMAT_R16G16B16A16_SFLOAT,  8,  4, CK_FLOAT16 },
    { "rgba32f", VK_FORMAT_R32G32B32A32_SFLOAT, 16,  4, CK_FLOAT32 },
    { "rg8",     VK_FORMAT_R8G8_UNORM,            2,  2, CK_UNORM8  },
    { "rg16",    VK_FORMAT_R16G16_UNORM,          4,  2, CK_UNORM16 },
    { "rg16f",   VK_FORMAT_R16G16_SFLOAT,         4,  2, CK_FLOAT16 },
    { "rg32f",   VK_FORMAT_R32G32_SFLOAT,         8,  2, CK_FLOAT32 },
    { "r8",      VK_FORMAT_R8_UNORM,              1,  1, CK_UNORM8  },
    { "r16f",    VK_FORMAT_R16_SFLOAT,            2,  1, CK_FLOAT16 },
    { "r32f",    VK_FORMAT_R32_SFLOAT,            4,  1, CK_FLOAT32 },
    { "r32u",    VK_FORMAT_R32_UINT,              4,  1, CK_UINT32  },
    { "r32i",    VK_FORMAT_R32_SINT,              4,  1, CK_SINT32  },
};
static const struct FmtInfo *fmt_of(const char *s) {
    if (!s) return NULL;
    for (size_t i = 0; i < sizeof(FMTS) / sizeof(FMTS[0]); i++)
        if (strcmp(FMTS[i].name, s) == 0) return &FMTS[i];
    return NULL;
}

/* ------------------------------------------------------------------ */
/* run configuration (argv-driven)                                     */

struct TexSpec {
    int set, binding;
    const char *file; /* raw source dump; NULL = zero-fill */
    int w, h, d; /* sampled image depth; 1 for ordinary 2D textures */
    const struct FmtInfo *fmt;
    int point; /* 0 = linear, 1 = nearest */
    VkImage image;
    VkImageView view;
    VkDeviceMemory mem;
    VkSampler sampler;
    VkFramebuffer fb; /* graphics RT only */
};

struct RunCfg {
    const char *vs, *ps, *cs;
    const char *evs, *eps, *ecs;
    int w, h, frames;
    int rtw, rth; /* attachment dims (0 = use w/h) */
    const struct FmtInfo *rtfmt;
    int gx, gy, gz; /* compute groups */
    int ubosize;
    const char *ubo;
    struct TexSpec tex[MAX_SET1];
    int ntex;
    struct TexSpec sto[MAX_SET2];
    int nsto;
    struct TexSpec rt[MAX_RT];
    int nrt;
    const char *stats;
    const char *dumps[MAX_RT];
    int ndumps;
    int validComps; /* channels 0..validComps-1 are shader-written; the rest are undefined-by-spec */
    int timestamps; /* request Vulkan device timestamp queries when supported */
    uint32_t timestampValidBits;
    double timestampPeriodNs;
    int gpuTimingAvailable;
    double gpuTimeMs;
};

/* ------------------------------------------------------------------ */
/* file IO                                                             */

static char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) die(2, "cannot open %s", path);
    if (fseek(f, 0, SEEK_END) != 0) die(2, "cannot seek %s", path);
    long n = ftell(f);
    if (n < 0) die(2, "cannot size %s", path);
    if (fseek(f, 0, SEEK_SET) != 0) die(2, "cannot rewind %s", path);
    char *buf = xmalloc((size_t)n + 1);
    if (n > 0 && fread(buf, 1, (size_t)n, f) != (size_t)n) die(2, "short read %s", path);
    fclose(f);
    buf[n] = 0;
    *out_len = (size_t)n;
    return buf;
}

/* ------------------------------------------------------------------ */
/* vulkan helpers                                                      */

static uint32_t find_mem(VkPhysicalDevice pd, VkMemoryRequirements req,
                         VkMemoryPropertyFlags props) {
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((req.memoryTypeBits & (1u << i)) &&
            (mp.memoryTypes[i].propertyFlags & props) == props)
            return i;
    die(5, "no memory type (req=0x%x want=0x%x)", req.memoryTypeBits, (unsigned)props);
    return 0;
}

static void make_image(VkDevice dev, VkPhysicalDevice pd, int w, int h, int d,
                       VkFormat fmt, VkImageUsageFlags usage, VkImage *img,
                       VkDeviceMemory *mem) {
    if (w <= 0 || h <= 0 || d <= 0)
        die(2, "image dimensions must be positive (%dx%dx%d)", w, h, d);
    VkImageCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = d > 1 ? VK_IMAGE_TYPE_3D : VK_IMAGE_TYPE_2D,
        .format = fmt,
        .extent = { (uint32_t)w, (uint32_t)h, (uint32_t)d },
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = usage | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VKCHECK(vkCreateImage(dev, &ici, 0, img));
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(dev, *img, &req);
    VkMemoryAllocateInfo ai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size,
        .memoryTypeIndex = find_mem(pd, req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
    };
    VKCHECK(vkAllocateMemory(dev, &ai, 0, mem));
    VKCHECK(vkBindImageMemory(dev, *img, *mem, 0));
}

static VkDeviceMemory g_stage_mem;

static void upload_image(VkDevice dev, VkPhysicalDevice pd, VkQueue queue,
                         VkCommandPool pool, VkImage img, int w, int h, int d,
                         const struct FmtInfo *fmt, const char *file) {
    VkDeviceSize row = (VkDeviceSize)w * fmt->cpp;
    VkDeviceSize rowPitch = (row + 15) & ~(VkDeviceSize)15;
    VkDeviceSize slicePitch = rowPitch * (VkDeviceSize)h;
    VkDeviceSize tightSliceBytes = row * (VkDeviceSize)h;
    VkDeviceSize bytes = slicePitch * (VkDeviceSize)d;
    VkBufferCreateInfo bci = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = bytes,
        .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };
    VkBuffer stage;
    VKCHECK(vkCreateBuffer(dev, &bci, 0, &stage));
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, stage, &req);
    VkMemoryAllocateInfo ai = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size,
        .memoryTypeIndex = find_mem(pd, req,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
    };
    VKCHECK(vkAllocateMemory(dev, &ai, 0, &g_stage_mem));
    VKCHECK(vkBindBufferMemory(dev, stage, g_stage_mem, 0));
    void *ptr;
    VKCHECK(vkMapMemory(dev, g_stage_mem, 0, req.size, 0, &ptr));
    memset(ptr, 0, (size_t)req.size);
    if (file) {
        size_t flen;
        char *data = read_file(file, &flen);
        VkDeviceSize expectedBytes = row * (VkDeviceSize)h * (VkDeviceSize)d;
        if ((VkDeviceSize)flen != expectedBytes)
            die(2, "texture %s: expected %llu bytes for %dx%dx%d, got %zu", file,
                (unsigned long long)expectedBytes, w, h, d, flen);
        for (int z = 0; z < d; z++) {
            for (int y = 0; y < h; y++) {
                memcpy((char *)ptr + (VkDeviceSize)z * slicePitch + (VkDeviceSize)y * rowPitch,
                       data + (VkDeviceSize)z * tightSliceBytes + (VkDeviceSize)y * row,
                       (size_t)row);
            }
        }
        free(data);
    }
    vkUnmapMemory(dev, g_stage_mem);

    VkCommandBufferAllocateInfo cai = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };
    VkCommandBuffer cmd;
    VKCHECK(vkAllocateCommandBuffers(dev, &cai, &cmd));
    VkCommandBufferBeginInfo bi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    VKCHECK(vkBeginCommandBuffer(cmd, &bi));
    VkImageMemoryBarrier b1 = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = 0,
        .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
        .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .image = img,
        .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, 0, 0, 0, 1, &b1);
    VkBufferImageCopy copy = {
        .bufferOffset = 0,
        /* The staging buffer pads rows to 16 bytes. Explicit pitches keep
         * each row and each 3D slice aligned with the copied texel layout. */
        .bufferRowLength = rowPitch == row ? 0u : (uint32_t)(rowPitch / fmt->cpp),
        .bufferImageHeight = rowPitch == row ? 0u : (uint32_t)h,
        .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
        .imageOffset = { 0, 0, 0 },
        .imageExtent = { (uint32_t)w, (uint32_t)h, (uint32_t)d },
    };
    vkCmdCopyBufferToImage(cmd, stage, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
    VkImageMemoryBarrier b2 = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_SHADER_READ_BIT,
        .oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        .image = img,
        .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                         0, 0, 0, 0, 0, 1, &b2);
    VKCHECK(vkEndCommandBuffer(cmd));
    VkSubmitInfo si = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                        .commandBufferCount = 1, .pCommandBuffers = &cmd };
    VKCHECK(vkQueueSubmit(queue, 1, &si, 0));
    VKCHECK(vkQueueWaitIdle(queue));
    vkFreeCommandBuffers(dev, pool, 1, &cmd);
    vkDestroyBuffer(dev, stage, 0);
    vkFreeMemory(dev, g_stage_mem, 0);
}

/* ------------------------------------------------------------------ */
/* stats                                                               */

static void write_stats(const char *path, const void *pixels, int w, int h,
                        const struct FmtInfo *fmt, int frames,
                        int gpu_timing_available, double gpu_time_ms,
                        uint32_t timestamp_valid_bits, double timestamp_period_ns) {
    const uint8_t *p = pixels;
    double mins[4] = { 1e300, 1e300, 1e300, 1e300 };
    double maxs[4] = { -1e300, -1e300, -1e300, -1e300 };
    double sums[4] = { 0, 0, 0, 0 };
    long long nan_count = 0, inf_count = 0;
    const long long npix = (long long)w * h;
    uint64_t hash = 1469598103934665603ULL; /* FNV-1a 64 */

    for (long long i = 0; i < npix; i++) {
        const uint8_t *px = p + i * fmt->cpp;
        for (int c = 0; c < fmt->comps; c++) {
            if (c >= g_validComps) break; /* undefined channels: skip, they are not shader-written */
            double v;
            switch (fmt->kind) {
            case CK_UNORM8:  v = px[c] / 255.0; break;
            case CK_UNORM16: { uint16_t u16; memcpy(&u16, px + c * 2, 2); v = u16 / 65535.0; break; }
            case CK_FLOAT16: {
                uint16_t h16;
                memcpy(&h16, px + c * 2, 2);
                uint32_t bits = (uint32_t)h16 << 16; /* f16 -> f32 bits */
                float f;
                memcpy(&f, &bits, 4);
                v = f;
                break;
            }
            case CK_FLOAT32: { float f; memcpy(&f, px + c * 4, 4); v = f; break; }
            case CK_UINT32:  { uint32_t u; memcpy(&u, px + c * 4, 4); v = (double)u; break; }
            case CK_SINT32:  { int32_t s; memcpy(&s, px + c * 4, 4); v = (double)s; break; }
            default: v = 0; break;
            }
            if (v != v) nan_count++;
            else if (isinf(v)) inf_count++;
            else {
                if (v < mins[c]) mins[c] = v;
                if (v > maxs[c]) maxs[c] = v;
                sums[c] += v;
            }
        }
        for (int b = 0; b < fmt->cpp; b++) {
            hash ^= px[b];
            hash *= 1099511628211ULL;
        }
    }

    char *out = xmalloc(4096);
    char *o = out;
    o += snprintf(o, 320,
        "{\n  \"width\": %d,\n  \"height\": %d,\n  \"format\": \"%s\",\n"
        "  \"frames\": %d,\n  \"pixel_count\": %lld,\n  \"nan_count\": %lld,"
        "\n  \"inf_count\": %lld,\n",
        w, h, fmt->name, frames, npix, nan_count, inf_count);
    o += snprintf(o, 144, "  \"min\": [%.6g, %.6g, %.6g, %.6g],\n",
                  mins[0], mins[1], mins[2], mins[3]);
    o += snprintf(o, 144, "  \"max\": [%.6g, %.6g, %.6g, %.6g],\n",
                  maxs[0], maxs[1], maxs[2], maxs[3]);
    o += snprintf(o, 144, "  \"mean\": [%.6g, %.6g, %.6g, %.6g],\n",
                  sums[0] / (double)npix, sums[1] / (double)npix,
                  sums[2] / (double)npix, sums[3] / (double)npix);
    o += snprintf(o, 64, "  \"hash\": \"%016llx\",\n", (unsigned long long)hash);
    o += snprintf(o, 128,
        "  \"all_zero\": %s,\n  \"gpu_timing_available\": %s,\n",
        (nan_count == 0 && inf_count == 0 && maxs[0] <= 0.0 && maxs[1] <= 0.0
         && maxs[2] <= 0.0 && maxs[3] <= 0.0) ? "true" : "false",
        gpu_timing_available ? "true" : "false");
    if (gpu_timing_available)
        o += snprintf(o, 96, "  \"gpu_time_ms\": %.9g,\n", gpu_time_ms);
    else
        o += snprintf(o, 64, "  \"gpu_time_ms\": null,\n");
    snprintf(o, 160,
        "  \"gpu_timestamp_valid_bits\": %u,\n"
        "  \"gpu_timestamp_period_ns\": %.9g\n}\n",
        timestamp_valid_bits, timestamp_period_ns);
    FILE *f = fopen(path, "wb");
    if (!f) die(2, "cannot write %s", path);
    fwrite(out, 1, strlen(out), f);
    fclose(f);
    free(out);
}

/* ------------------------------------------------------------------ */
/* execution                                                           */

static void do_run(VkPhysicalDevice pd, VkDevice dev, uint32_t qfam,
                   VkQueue queue, VkCommandPool pool, struct RunCfg *cfg) {
    const int is_compute = cfg->cs != NULL;
    const int nout = is_compute ? 1 : (cfg->nrt > 0 ? cfg->nrt : 1);
    const int rtw = cfg->nrt > 0 ? cfg->rt[0].w : (cfg->rtw > 0 ? cfg->rtw : cfg->w);
    const int rth = cfg->nrt > 0 ? cfg->rt[0].h : (cfg->rth > 0 ? cfg->rth : cfg->h);
    VkPhysicalDeviceProperties device_properties;
    vkGetPhysicalDeviceProperties(pd, &device_properties);
    if (!is_compute) {
        if (nout > MAX_RT) die(3, "MRT count %d exceeds executor limit %d", nout, MAX_RT);
        if ((uint32_t)nout > device_properties.limits.maxColorAttachments
            || (uint32_t)nout > device_properties.limits.maxFragmentOutputAttachments)
            die(3, "device supports fewer color outputs than requested (%d)", nout);
        for (int i = 0; i < nout; i++) {
            const struct TexSpec *t = cfg->nrt > 0 ? &cfg->rt[i] : NULL;
            const int tw = t ? t->w : rtw, th = t ? t->h : rth;
            if (tw != rtw || th != rth)
                die(3, "MRT dimensions must match (target 0 is %dx%d, target %d is %dx%d)", rtw, rth, i, tw, th);
            const struct FmtInfo *fmt = t ? t->fmt : cfg->rtfmt;
            VkFormatProperties format_properties;
            vkGetPhysicalDeviceFormatProperties(pd, fmt->vk, &format_properties);
            if (!(format_properties.optimalTilingFeatures & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT))
                die(3, "render-target format %s is not supported for optimal color attachments", fmt->name);
        }
    }

    /* shader modules */
    VkShaderModule mods[2] = { 0, 0 };
    int nmods = 0;
    const char *spv[2] = { is_compute ? cfg->cs : cfg->vs, is_compute ? NULL : cfg->ps };
    for (int i = 0; i < 2; i++) {
        if (!spv[i]) continue;
        size_t len;
        char *code = read_file(spv[i], &len);
        if (len == 0 || len % 4 != 0) die(2, "%s: bad SPIR-V size %zu", spv[i], len);
        VkShaderModuleCreateInfo mi = {
            .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
            .codeSize = len, .pCode = (const uint32_t *)code,
        };
        VKCHECK(vkCreateShaderModule(dev, &mi, 0, &mods[nmods++]));
        free(code);
    }

    /* fixed pipeline layout: set0 = UBO, set1 = MAX_SET1 sampled,
     * set2 = MAX_SET2 storage. Modules may declare any subset; unused
     * bindings in the layout are legal. */
    /* THREE separate layouts — one resource type per set, mirroring the
     * compiler's scheme (set0=UBO, set1=combined image samplers,
     * set2=storage images). Reusing ONE mega-layout for all three sets is
     * spec-legal but corrupts llvmpipe's heap during pipeline compilation
     * at several binding counts (observed: 4/20/28/32/40 CIS bindings)
     * because identical binding numbers map to conflicting types. */
    VkShaderStageFlags all = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT |
                             VK_SHADER_STAGE_COMPUTE_BIT;
    VkDescriptorSetLayoutBinding lb0 = { 0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, all, 0 };
    VkDescriptorSetLayoutBinding lb1[MAX_SET1];
    for (int i = 0; i < MAX_SET1; i++)
        lb1[i] = (VkDescriptorSetLayoutBinding) {
            (uint32_t)i, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, all, 0
        };
    VkDescriptorSetLayoutBinding lb2[MAX_SET2];
    for (int i = 0; i < MAX_SET2; i++)
        lb2[i] = (VkDescriptorSetLayoutBinding) {
            (uint32_t)i, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1, all, 0
        };
    VkDescriptorSetLayoutCreateInfo dl0 = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = 1, .pBindings = &lb0,
    };
    VkDescriptorSetLayoutCreateInfo dl1 = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = MAX_SET1, .pBindings = lb1,
    };
    VkDescriptorSetLayoutCreateInfo dl2 = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = MAX_SET2, .pBindings = lb2,
    };
    VkDescriptorSetLayout dsl0, dsl1, dsl2;
    VKCHECK(vkCreateDescriptorSetLayout(dev, &dl0, 0, &dsl0));
    VKCHECK(vkCreateDescriptorSetLayout(dev, &dl1, 0, &dsl1));
    VKCHECK(vkCreateDescriptorSetLayout(dev, &dl2, 0, &dsl2));
    VkDescriptorSetLayout dsl3[3] = { dsl0, dsl1, dsl2 };
    VkPipelineLayoutCreateInfo plci = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .setLayoutCount = 3, .pSetLayouts = dsl3,
    };
    VkPipelineLayout playout;
    VKCHECK(vkCreatePipelineLayout(dev, &plci, 0, &playout));

    VkPipeline pipe = 0;
    VkRenderPass rpass = 0;
    if (!is_compute) {
        VkPipelineShaderStageCreateInfo stages[2] = {
            {
                .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = VK_SHADER_STAGE_VERTEX_BIT,
                .module = mods[0], .pName = cfg->evs,
            },
            {
                .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
                .module = mods[1], .pName = cfg->eps,
            },
        };
        VkAttachmentDescription attachments[MAX_RT];
        VkAttachmentReference color_refs[MAX_RT];
        VkPipelineColorBlendAttachmentState blend_attachments[MAX_RT];
        memset(attachments, 0, sizeof(attachments));
        for (int i = 0; i < nout; i++) {
            const struct FmtInfo *fmt = cfg->nrt > 0 ? cfg->rt[i].fmt : cfg->rtfmt;
            attachments[i] = (VkAttachmentDescription) {
                .format = fmt->vk, .samples = VK_SAMPLE_COUNT_1_BIT,
                .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
                .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
                .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
                .finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            };
            color_refs[i] = (VkAttachmentReference) { (uint32_t)i, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
            blend_attachments[i] = (VkPipelineColorBlendAttachmentState) { .colorWriteMask = 0xf };
        }
        VkSubpassDescription sub = {
            .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = (uint32_t)nout, .pColorAttachments = color_refs,
        };
        VkRenderPassCreateInfo rpci = {
            .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = (uint32_t)nout, .pAttachments = attachments,
            .subpassCount = 1, .pSubpasses = &sub,
        };
        VKCHECK(vkCreateRenderPass(dev, &rpci, 0, &rpass));

        VkPipelineVertexInputStateCreateInfo vi = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
        };
        VkPipelineInputAssemblyStateCreateInfo ia = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
            .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
        };
        VkViewport vp = { 0, 0, (float)rtw, (float)rth, 0, 1 };
        VkRect2D sc = { { 0, 0 }, { (uint32_t)rtw, (uint32_t)rth } };
        VkPipelineViewportStateCreateInfo vs = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
            .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc,
        };
        VkPipelineRasterizationStateCreateInfo rs = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .polygonMode = VK_POLYGON_MODE_FILL,
            .cullMode = VK_CULL_MODE_NONE,
            .frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE,
            .lineWidth = 1,
        };
        VkPipelineMultisampleStateCreateInfo ms = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
            .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
        };
        VkPipelineDepthStencilStateCreateInfo ds = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        };
        VkPipelineColorBlendStateCreateInfo cb = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
            .attachmentCount = (uint32_t)nout, .pAttachments = blend_attachments,
        };
        VkGraphicsPipelineCreateInfo gpi = {
            .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
            .stageCount = 2, .pStages = stages,
            .pVertexInputState = &vi, .pInputAssemblyState = &ia,
            .pViewportState = &vs, .pRasterizationState = &rs,
            .pMultisampleState = &ms, .pDepthStencilState = &ds,
            .pColorBlendState = &cb, .layout = playout,
            .renderPass = rpass, .subpass = 0,
        };
        VKCHECK(vkCreateGraphicsPipelines(dev, 0, 1, &gpi, 0, &pipe));
    } else {
        VkPipelineShaderStageCreateInfo stage = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            .stage = VK_SHADER_STAGE_COMPUTE_BIT,
            .module = mods[0], .pName = cfg->ecs,
        };
        VkComputePipelineCreateInfo cpi = {
            .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
            .stage = stage, .layout = playout,
        };
        VKCHECK(vkCreateComputePipelines(dev, 0, 1, &cpi, 0, &pipe));
    }

    /* UBO (host-visible; small). ALWAYS created: ReShade modules declare
     * the set0/binding0 cbuffer even when a given entry point never reads
     * it, and an undefined-but-dereferenced descriptor is real UB
     * (observed as heap corruption on llvmpipe). */
    VkBuffer ubo = 0;
    VkDeviceMemory ubomem = 0;
    void *uboptr = 0;
    {
        VkDeviceSize size = cfg->ubosize > 0 ? (VkDeviceSize)cfg->ubosize : 256;
        VkBufferCreateInfo bci = {
            .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
            .size = size,
            .usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT,
            .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        };
        VKCHECK(vkCreateBuffer(dev, &bci, 0, &ubo));
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(dev, ubo, &req);
        VkMemoryAllocateInfo ai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = req.size,
            .memoryTypeIndex = find_mem(pd, req,
                VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
        };
        VKCHECK(vkAllocateMemory(dev, &ai, 0, &ubomem));
        VKCHECK(vkBindBufferMemory(dev, ubo, ubomem, 0));
        VKCHECK(vkMapMemory(dev, ubomem, 0, req.size, 0, &uboptr));
        memset(uboptr, 0, (size_t)req.size);
        if (cfg->ubo) {
            size_t flen;
            char *d = read_file(cfg->ubo, &flen);
            if ((VkDeviceSize)flen < size)
                die(2, "ubo blob %zu < declared %lld bytes", flen, (long long)size);
            memcpy(uboptr, d, (size_t)size);
            free(d);
        }
    }

    /* sampled source textures */
    for (int i = 0; i < cfg->ntex; i++) {
        struct TexSpec *t = &cfg->tex[i];
        make_image(dev, pd, t->w, t->h, t->d, t->fmt->vk, VK_IMAGE_USAGE_SAMPLED_BIT,
                   &t->image, &t->mem);
        VkImageViewCreateInfo vci = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = t->image,
            .viewType = t->d > 1 ? VK_IMAGE_VIEW_TYPE_3D : VK_IMAGE_VIEW_TYPE_2D,
            .format = t->fmt->vk,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        VKCHECK(vkCreateImageView(dev, &vci, 0, &t->view));
        VkSamplerCreateInfo sci = {
            .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = t->point ? VK_FILTER_NEAREST : VK_FILTER_LINEAR,
            .minFilter = t->point ? VK_FILTER_NEAREST : VK_FILTER_LINEAR,
            .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
            .addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT,
            .maxLod = 0.0f,
        };
        VKCHECK(vkCreateSampler(dev, &sci, 0, &t->sampler));
    }

    /* default fallback texture for any set1 slot the driver did not name:
     * modules declare every sampler of the effect even when a given entry
     * point never samples it; an undefined descriptor deref is real UB. */
    struct TexSpec fallback;
    memset(&fallback, 0, sizeof(fallback));
    fallback.w = fallback.h = 4;
    fallback.fmt = &FMTS[2]; /* rgba32f */
    {
        int have[MAX_SET1];
        memset(have, 0, sizeof(have));
        for (int i = 0; i < cfg->ntex; i++)
            if (cfg->tex[i].set == 1 && cfg->tex[i].binding >= 0 && cfg->tex[i].binding < MAX_SET1)
                have[cfg->tex[i].binding] = 1;
        int need = 0;
        for (int b = 0; b < MAX_SET1; b++) need += !have[b];
        if (need > 0) {
            fallback.d = 1;
            make_image(dev, pd, 4, 4, 1, fallback.fmt->vk, VK_IMAGE_USAGE_SAMPLED_BIT,
                       &fallback.image, &fallback.mem);
            VkImageViewCreateInfo vci = {
                .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                .image = fallback.image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
                .format = fallback.fmt->vk,
                .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
            };
            VKCHECK(vkCreateImageView(dev, &vci, 0, &fallback.view));
            VkSamplerCreateInfo sci = {
                .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                .magFilter = VK_FILTER_LINEAR, .minFilter = VK_FILTER_LINEAR,
                .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST,
                .addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT,
                .addressModeV = VK_SAMPLER_ADDRESS_MODE_REPEAT,
                .addressModeW = VK_SAMPLER_ADDRESS_MODE_REPEAT,
                .maxLod = 0.0f,
            };
            VKCHECK(vkCreateSampler(dev, &sci, 0, &fallback.sampler));
            upload_image(dev, pd, queue, pool, fallback.image, 4, 4, 1, fallback.fmt, NULL);
        }
    }

    /* storage images */
    for (int i = 0; i < cfg->nsto; i++) {
        struct TexSpec *t = &cfg->sto[i];
        t->d = 1;
        make_image(dev, pd, t->w, t->h, 1, t->fmt->vk, VK_IMAGE_USAGE_STORAGE_BIT,
                   &t->image, &t->mem);
        VkImageViewCreateInfo vci = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = t->image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
            .format = t->fmt->vk,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        VKCHECK(vkCreateImageView(dev, &vci, 0, &t->view));
    }

    /* descriptor pool + sets (3 sets, one layout) */
    VkDescriptorPoolSize sizes[3] = {
        { VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1 },
        { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, MAX_SET1 },
        { VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, MAX_SET2 },
    };
    VkDescriptorPoolCreateInfo pci2 = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = 3, .poolSizeCount = 3, .pPoolSizes = sizes,
    };
    VkDescriptorPool dpool;
    VKCHECK(vkCreateDescriptorPool(dev, &pci2, 0, &dpool));
    VkDescriptorSetAllocateInfo dai = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
        .descriptorPool = dpool, .descriptorSetCount = 3, .pSetLayouts = dsl3,
    };
    VkDescriptorSet dsets[3];
    VKCHECK(vkAllocateDescriptorSets(dev, &dai, dsets));

    VkWriteDescriptorSet writes[1 + MAX_SET1 + MAX_SET2];
    VkDescriptorBufferInfo binfo[1];
    VkDescriptorImageInfo iinfo[1 + MAX_SET1 + MAX_SET2];
    int nw = 0, nii = 0;
    if (ubo) {
        binfo[0] = (VkDescriptorBufferInfo) { ubo, 0, VK_WHOLE_SIZE };
        writes[nw++] = (VkWriteDescriptorSet) {
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = dsets[0], .dstBinding = 0, .descriptorCount = 1,
            .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
            .pBufferInfo = &binfo[0],
        };
    }
    for (int i = 0; i < cfg->ntex; i++) {
        struct TexSpec *t = &cfg->tex[i];
        iinfo[nii] = (VkDescriptorImageInfo) {
            t->sampler, t->view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        };
        writes[nw++] = (VkWriteDescriptorSet) {
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = dsets[t->set], .dstBinding = (uint32_t)t->binding,
            .descriptorCount = 1,
            .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .pImageInfo = &iinfo[nii],
        };
        nii++;
    }
    {
        int have[MAX_SET1];
        memset(have, 0, sizeof(have));
        for (int i = 0; i < cfg->ntex; i++)
            if (cfg->tex[i].set == 1 && cfg->tex[i].binding >= 0 && cfg->tex[i].binding < MAX_SET1)
                have[cfg->tex[i].binding] = 1;
        for (int b = 0; b < MAX_SET1; b++) {
            if (have[b] || !fallback.sampler) continue;
            iinfo[nii] = (VkDescriptorImageInfo) {
                fallback.sampler, fallback.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
            };
            writes[nw++] = (VkWriteDescriptorSet) {
                .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                .dstSet = dsets[1], .dstBinding = (uint32_t)b,
                .descriptorCount = 1,
                .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .pImageInfo = &iinfo[nii],
            };
            nii++;
        }
    }
    for (int i = 0; i < cfg->nsto; i++) {
        struct TexSpec *t = &cfg->sto[i];
        iinfo[nii] = (VkDescriptorImageInfo) { 0, t->view, VK_IMAGE_LAYOUT_GENERAL };
        writes[nw++] = (VkWriteDescriptorSet) {
            .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = dsets[t->set], .dstBinding = (uint32_t)t->binding,
            .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
            .pImageInfo = &iinfo[nii],
        };
        nii++;
    }
    if (nw > 0) vkUpdateDescriptorSets(dev, (uint32_t)nw, writes, 0, 0);

    /* upload source textures */
    for (int i = 0; i < cfg->ntex; i++) {
        struct TexSpec *t = &cfg->tex[i];
        upload_image(dev, pd, queue, pool, t->image, t->w, t->h, t->d, t->fmt, t->file);
    }

    struct TexSpec single_rt;
    memset(&single_rt, 0, sizeof(single_rt));
    struct TexSpec *out_rts = NULL;
    VkFramebuffer framebuffer = VK_NULL_HANDLE;
    VkImageView rt_views[MAX_RT] = { VK_NULL_HANDLE };
    if (is_compute) {
        if (cfg->nsto == 0) die(3, "compute run without a storage image to read back");
        out_rts = cfg->sto;
    } else {
        if (cfg->nrt > 0) out_rts = cfg->rt;
        else {
            single_rt.w = rtw; single_rt.h = rth; single_rt.fmt = cfg->rtfmt;
            out_rts = &single_rt;
        }
        for (int i = 0; i < nout; i++) {
            struct TexSpec *target = &out_rts[i];
            const struct FmtInfo *fmt = cfg->nrt > 0 ? target->fmt : cfg->rtfmt;
            target->w = rtw; target->h = rth; target->fmt = fmt;
            target->d = 1;
            make_image(dev, pd, rtw, rth, 1, fmt->vk, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                       &target->image, &target->mem);
            VkImageViewCreateInfo vci = {
                .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                .image = target->image, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = fmt->vk,
                .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
            };
            VKCHECK(vkCreateImageView(dev, &vci, 0, &target->view));
            rt_views[i] = target->view;
        }
        VkFramebufferCreateInfo fci = {
            .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = rpass, .attachmentCount = (uint32_t)nout,
            .pAttachments = rt_views, .width = (uint32_t)rtw, .height = (uint32_t)rth, .layers = 1,
        };
        VKCHECK(vkCreateFramebuffer(dev, &fci, 0, &framebuffer));
    }

    /* Optional device-side timing. Lack of timestamp support or query-pool
     * creation failure is non-fatal; render/compute behavior is unchanged. */
    VkQueryPool timestamp_pool = VK_NULL_HANDLE;
    if (cfg->timestamps && cfg->timestampValidBits > 0
        && cfg->timestampPeriodNs > 0.0 && isfinite(cfg->timestampPeriodNs)) {
        VkQueryPoolCreateInfo qpi = {
            .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
            .queryType = VK_QUERY_TYPE_TIMESTAMP,
            .queryCount = 2,
        };
        if (vkCreateQueryPool(dev, &qpi, 0, &timestamp_pool) != VK_SUCCESS)
            timestamp_pool = VK_NULL_HANDLE;
    }

    /* record + submit */
    VkCommandBufferAllocateInfo cai = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };
    VkCommandBuffer cmd;
    VKCHECK(vkAllocateCommandBuffers(dev, &cai, &cmd));
    VkCommandBufferBeginInfo bi = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    VKCHECK(vkBeginCommandBuffer(cmd, &bi));
    /* Storage images must be in GENERAL before any compute access. */
    if (is_compute && cfg->nsto > 0) {
        VkImageMemoryBarrier init_barriers[MAX_SET2];
        memset(init_barriers, 0, sizeof(init_barriers));
        for (int i = 0; i < cfg->nsto; i++) {
            init_barriers[i] = (VkImageMemoryBarrier) {
                .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                .srcAccessMask = 0,
                .dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT,
                .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_GENERAL,
                .image = cfg->sto[i].image,
                .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
            };
        }
        vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            0, 0, 0, 0, 0, (uint32_t)cfg->nsto, init_barriers);
    }
    if (timestamp_pool) {
        vkCmdResetQueryPool(cmd, timestamp_pool, 0, 2);
        vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, timestamp_pool, 0);
    }
    if (!is_compute) {
        VkClearValue clears[MAX_RT];
        memset(clears, 0, sizeof(clears));
        VkRenderPassBeginInfo rbi = {
            .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = rpass, .framebuffer = framebuffer,
            .renderArea = { { 0, 0 }, { (uint32_t)rtw, (uint32_t)rth } },
            .clearValueCount = (uint32_t)nout, .pClearValues = clears,
        };
        vkCmdBeginRenderPass(cmd, &rbi, VK_SUBPASS_CONTENTS_INLINE);
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, playout,
                                0, 3, dsets, 0, 0);
        for (int f = 0; f < cfg->frames; f++)
            vkCmdDraw(cmd, 3, 1, 0, 0);
        vkCmdEndRenderPass(cmd);
    } else {
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, playout,
                                0, 3, dsets, 0, 0);
        /*
         * Repeated dispatches target the same storage image. Order earlier
         * shader writes before later reads/writes; identical output values do
         * not remove Vulkan's storage-image memory-dependency requirement.
         */
        const VkMemoryBarrier repeat_dispatch_barrier = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
            .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
            .dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT,
        };
        for (int f = 0; f < cfg->frames; f++) {
            if (f > 0) {
                vkCmdPipelineBarrier(cmd,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                    0, 1, &repeat_dispatch_barrier, 0, 0, 0, 0);
            }
            vkCmdDispatch(cmd, (uint32_t)cfg->gx, (uint32_t)cfg->gy, (uint32_t)cfg->gz);
        }
    }
    if (timestamp_pool)
        vkCmdWriteTimestamp(cmd, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, timestamp_pool, 1);

    VkImageMemoryBarrier output_barriers[MAX_RT];
    memset(output_barriers, 0, sizeof(output_barriers));
    for (int i = 0; i < nout; i++) {
        output_barriers[i] = (VkImageMemoryBarrier) {
            .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .srcAccessMask = is_compute ? VK_ACCESS_SHADER_WRITE_BIT : VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT,
            .oldLayout = is_compute ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            .image = out_rts[i].image,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
    }
    vkCmdPipelineBarrier(cmd, is_compute ? VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT : VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, 0, 0, 0, (uint32_t)nout, output_barriers);
    VKCHECK(vkEndCommandBuffer(cmd));
    VkSubmitInfo si = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                        .commandBufferCount = 1, .pCommandBuffers = &cmd };
    VKCHECK(vkQueueSubmit(queue, 1, &si, 0));
    VKCHECK(vkQueueWaitIdle(queue));

    if (timestamp_pool) {
        uint64_t timestamp_values[2] = { 0, 0 };
        VkResult query_result = vkGetQueryPoolResults(
            dev, timestamp_pool, 0, 2, sizeof(timestamp_values), timestamp_values,
            sizeof(uint64_t), VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT);
        if (query_result == VK_SUCCESS) {
            const uint32_t bits = cfg->timestampValidBits > 64
                ? 64 : cfg->timestampValidBits;
            const uint64_t mask = bits >= 64
                ? UINT64_MAX : ((UINT64_C(1) << bits) - UINT64_C(1));
            const uint64_t elapsed_ticks = (timestamp_values[1] - timestamp_values[0]) & mask;
            const double elapsed_ms = (double)elapsed_ticks
                * cfg->timestampPeriodNs / 1000000.0;
            if (isfinite(elapsed_ms) && elapsed_ms >= 0.0) {
                cfg->gpuTimeMs = elapsed_ms;
                cfg->gpuTimingAvailable = 1;
            }
        }
    }

    /* Read outputs independently. Stats describe target zero; --dump paths
     * are ordered exactly like RenderTarget / RenderTargetN. */
    for (int oi = 0; oi < nout; oi++) {
        struct TexSpec *target = &out_rts[oi];
        const VkDeviceSize row = (VkDeviceSize)target->w * target->fmt->cpp;
        const VkDeviceSize pitch = (row + 255) & ~(VkDeviceSize)255;
        const VkDeviceSize bytes = pitch * target->h;
        VkBufferCreateInfo bci2 = {
            .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = bytes,
            .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT, .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        };
        VkBuffer rb;
        VKCHECK(vkCreateBuffer(dev, &bci2, 0, &rb));
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(dev, rb, &req);
        VkMemoryAllocateInfo ai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = req.size,
            .memoryTypeIndex = find_mem(pd, req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
        };
        VkDeviceMemory rbmem;
        VKCHECK(vkAllocateMemory(dev, &ai, 0, &rbmem));
        VKCHECK(vkBindBufferMemory(dev, rb, rbmem, 0));
        void *rbptr;
        VKCHECK(vkMapMemory(dev, rbmem, 0, req.size, 0, &rbptr));

        VkCommandBuffer cmd2;
        VKCHECK(vkAllocateCommandBuffers(dev, &cai, &cmd2));
        VkCommandBufferBeginInfo bi2 = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
            .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
        };
        VKCHECK(vkBeginCommandBuffer(cmd2, &bi2));
        VkBufferImageCopy copy = {
            .bufferOffset = 0,
            .bufferRowLength = (uint32_t)(pitch / (VkDeviceSize)target->fmt->cpp),
            .bufferImageHeight = 0,
            .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .imageOffset = { 0, 0, 0 },
            .imageExtent = { (uint32_t)target->w, (uint32_t)target->h, 1 },
        };
        vkCmdCopyImageToBuffer(cmd2, target->image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, rb, 1, &copy);
        VKCHECK(vkEndCommandBuffer(cmd2));
        VkSubmitInfo si2 = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd2 };
        VKCHECK(vkQueueSubmit(queue, 1, &si2, 0));
        VKCHECK(vkQueueWaitIdle(queue));

        char *packed = xmalloc((size_t)row * (size_t)target->h);
        for (int y = 0; y < target->h; y++)
            memcpy(packed + (size_t)y * row, (char *)rbptr + (size_t)y * pitch, (size_t)row);
        if (oi == 0 && cfg->stats)
            write_stats(cfg->stats, packed, target->w, target->h, target->fmt, cfg->frames,
                        cfg->gpuTimingAvailable, cfg->gpuTimeMs,
                        cfg->timestampValidBits, cfg->timestampPeriodNs);
        if (oi < cfg->ndumps && cfg->dumps[oi]) {
            FILE *f = fopen(cfg->dumps[oi], "wb");
            if (!f) die(2, "cannot write %s", cfg->dumps[oi]);
            fwrite(packed, 1, (size_t)row * (size_t)target->h, f);
            fclose(f);
        }
        free(packed);
        vkUnmapMemory(dev, rbmem);
        vkFreeMemory(dev, rbmem, 0);
        vkDestroyBuffer(dev, rb, 0);
        vkFreeCommandBuffers(dev, pool, 1, &cmd2);
    }
    vkFreeCommandBuffers(dev, pool, 1, &cmd);
    if (timestamp_pool) vkDestroyQueryPool(dev, timestamp_pool, 0);

    if (!is_compute) {
        if (framebuffer) vkDestroyFramebuffer(dev, framebuffer, 0);
        for (int i = 0; i < nout; i++) {
            struct TexSpec *target = &out_rts[i];
            if (target->view) vkDestroyImageView(dev, target->view, 0);
            if (target->image) vkDestroyImage(dev, target->image, 0);
            if (target->mem) vkFreeMemory(dev, target->mem, 0);
        }
    }
    for (int i = 0; i < cfg->ntex; i++) {
        struct TexSpec *t = &cfg->tex[i];
        vkDestroySampler(dev, t->sampler, 0);
        vkDestroyImageView(dev, t->view, 0);
        vkDestroyImage(dev, t->image, 0);
        vkFreeMemory(dev, t->mem, 0);
    }
    for (int i = 0; i < cfg->nsto; i++) {
        struct TexSpec *t = &cfg->sto[i];
        vkDestroyImageView(dev, t->view, 0);
        vkDestroyImage(dev, t->image, 0);
        vkFreeMemory(dev, t->mem, 0);
    }
    vkDestroyDescriptorPool(dev, dpool, 0);
    if (fallback.sampler) {
        vkDestroySampler(dev, fallback.sampler, 0);
        vkDestroyImageView(dev, fallback.view, 0);
        vkDestroyImage(dev, fallback.image, 0);
        vkFreeMemory(dev, fallback.mem, 0);
    }
    if (ubo) {
        vkUnmapMemory(dev, ubomem);
        vkFreeMemory(dev, ubomem, 0);
        vkDestroyBuffer(dev, ubo, 0);
    }
    if (rpass) vkDestroyRenderPass(dev, rpass, 0);
    if (pipe) vkDestroyPipeline(dev, pipe, 0);
    vkDestroyPipelineLayout(dev, playout, 0);
    vkDestroyDescriptorSetLayout(dev, dsl0, 0);
    vkDestroyDescriptorSetLayout(dev, dsl1, 0);
    vkDestroyDescriptorSetLayout(dev, dsl2, 0);
    for (int i = 0; i < nmods; i++) vkDestroyShaderModule(dev, mods[i], 0);
}

/* ------------------------------------------------------------------ */
/* self-check                                                          */

static int self_check(void) {
    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "harness-vkexec",
        .apiVersion = VK_API_VERSION_1_3,
    };
    VkInstanceCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };
    VkInstance inst;
    VkResult r = vkCreateInstance(&ci, 0, &inst);
    if (r != VK_SUCCESS) {
        printf("{\"available\": false, \"error\": %d}\n", (int)r);
        return 4;
    }
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(inst, &n, 0);
    if (n == 0) {
        printf("{\"available\": false, \"devices\": []}\n");
        vkDestroyInstance(inst, 0);
        return 4;
    }
    VkPhysicalDevice *devs = xmalloc(n * sizeof(VkPhysicalDevice));
    vkEnumeratePhysicalDevices(inst, &n, devs);
    printf("{\n  \"available\": true,\n  \"devices\": [\n");
    for (uint32_t i = 0; i < n; i++) {
        VkPhysicalDeviceProperties p;
        vkGetPhysicalDeviceProperties(devs[i], &p);
        const char *ty = p.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU ? "cpu"
                       : p.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU ? "discrete"
                       : p.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU ? "integrated"
                       : p.deviceType == VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU ? "virtual"
                                                                             : "other";
        printf("    { \"name\": \"%s\", \"api\": \"%u.%u.%u\", \"type\": \"%s\", "
               "\"vendorId\": %u, \"deviceId\": %u, \"driverVersion\": %u, "
               "\"maxImageDimension2D\": %u, \"timestampPeriodNs\": %.9g }%s\n",
               p.deviceName, VK_API_VERSION_MAJOR(p.apiVersion),
               VK_API_VERSION_MINOR(p.apiVersion), VK_API_VERSION_PATCH(p.apiVersion),
               ty, p.vendorID, p.deviceID, p.driverVersion,
               p.limits.maxImageDimension2D, (double)p.limits.timestampPeriod,
               i + 1 < n ? "," : "");
    }
    printf("  ]\n}\n");
    free(devs);
    vkDestroyInstance(inst, 0);
    return 0;
}

/* ------------------------------------------------------------------ */
/* argv                                                                */

static struct RunCfg g_cfg;
static int g_device_index = 0;

static void parse_tex(struct TexSpec *t, const char *spec, int storage) {
    /* sampled: SET:BINDING=FILE:WxH[:D]:FMT[:linear|point]
     * storage: SET:BINDING=WxH:FMT */
    memset(t, 0, sizeof(*t));
    t->d = 1;
    const char *eq = strchr(spec, '=');
    if (!eq) die(2, "--tex/--sto needs SET:BINDING=...");
    if (sscanf(spec, "%d:%d", &t->set, &t->binding) != 2)
        die(2, "bad SET:BINDING in %s", spec);
    if (t->set < 0 || t->set > 2) die(2, "set index must be 0..2 in %s", spec);
    const char *body = eq + 1;
    if (storage) {
        char fmtname[64];
        if (sscanf(body, "%dx%d:%63s", &t->w, &t->h, fmtname) != 3)
            die(2, "bad storage spec %s", spec);
        t->fmt = fmt_of(fmtname);
        if (!t->fmt) die(3, "unsupported storage format '%s'", fmtname);
    } else {
        /* Parse from the right so Windows drive letters (C:\\...) remain
         * part of the file path instead of being mistaken for separators. */
        char fmtname[64], filter[64] = "linear";
        char *work = xstrdup(body);
        char *sep = strrchr(work, ':');
        if (!sep || !sep[1]) die(2, "bad tex spec %s", spec);
        if (snprintf(filter, sizeof(filter), "%s", sep + 1) >= (int)sizeof(filter))
            die(2, "texture filter too long in %s", spec);
        *sep = '\0';
        sep = strrchr(work, ':');
        if (!sep || !sep[1]) die(2, "bad tex spec %s", spec);
        if (snprintf(fmtname, sizeof(fmtname), "%s", sep + 1) >= (int)sizeof(fmtname))
            die(2, "texture format too long in %s", spec);
        *sep = '\0';
        sep = strrchr(work, ':');
        int consumed = 0;
        int dimsParsed = sscanf(sep + 1, "%dx%dx%d%n", &t->w, &t->h, &t->d, &consumed);
        if (dimsParsed != 3 || sep[1 + consumed] != '\0') {
            t->d = 1;
            consumed = 0;
            dimsParsed = sscanf(sep + 1, "%dx%d%n", &t->w, &t->h, &consumed);
            if (dimsParsed != 2 || sep[1 + consumed] != '\0')
                die(2, "bad texture dimensions in %s (expected WxH or WxHxD)", spec);
        }
        *sep = '\0';
        t->file = strcmp(work, "-") == 0 ? NULL : xstrdup(work);
        free(work);
        t->fmt = fmt_of(fmtname);
        if (!t->fmt) die(3, "unsupported texture format '%s'", fmtname);
        t->point = strcmp(filter, "point") == 0;
    }
    if (t->w <= 0 || t->h <= 0 || t->d <= 0)
        die(2, "texture dimensions must be positive in %s", spec);
}

static void parse_rt(struct TexSpec *t, const char *spec) {
    char fmtname[64];
    memset(t, 0, sizeof(*t));
    if (sscanf(spec, "%dx%d:%63s", &t->w, &t->h, fmtname) != 3)
        die(2, "bad --rt spec %s (expected WxH:FORMAT)", spec);
    t->fmt = fmt_of(fmtname);
    if (!t->fmt) die(3, "unsupported render-target format '%s'", fmtname);
    if (t->w <= 0 || t->h <= 0) die(2, "render-target dimensions must be positive in %s", spec);
}

static void parse_args(int argc, char **argv) {
    memset(&g_cfg, 0, sizeof(g_cfg));
    g_cfg.frames = 1;
    for (int i = 0; i < argc; i++) {
        const char *a = argv[i];
#define NEXT() ((++i < argc) ? argv[i] : (die(2, "missing value for %s", a), (char *)NULL))
        if (!strcmp(a, "--vs")) g_cfg.vs = NEXT();
        else if (!strcmp(a, "--ps")) g_cfg.ps = NEXT();
        else if (!strcmp(a, "--cs")) g_cfg.cs = NEXT();
        else if (!strcmp(a, "--evs")) g_cfg.evs = NEXT();
        else if (!strcmp(a, "--eps")) g_cfg.eps = NEXT();
        else if (!strcmp(a, "--ecs")) g_cfg.ecs = NEXT();
        else if (!strcmp(a, "--w")) g_cfg.w = atoi(NEXT());
        else if (!strcmp(a, "--h")) g_cfg.h = atoi(NEXT());
        else if (!strcmp(a, "--frames")) g_cfg.frames = atoi(NEXT());
        else if (!strcmp(a, "--rtw")) g_cfg.rtw = atoi(NEXT());
        else if (!strcmp(a, "--rth")) g_cfg.rth = atoi(NEXT());
        else if (!strcmp(a, "--rtformat")) {
            g_cfg.rtfmt = fmt_of(NEXT());
            if (!g_cfg.rtfmt) die(3, "unsupported rt format");
        } else if (!strcmp(a, "--rt")) {
            if (g_cfg.nrt >= MAX_RT) die(3, "too many render targets (max %d)", MAX_RT);
            parse_rt(&g_cfg.rt[g_cfg.nrt++], NEXT());
        } else if (!strcmp(a, "--gx")) g_cfg.gx = atoi(NEXT());
        else if (!strcmp(a, "--gy")) g_cfg.gy = atoi(NEXT());
        else if (!strcmp(a, "--gz")) g_cfg.gz = atoi(NEXT());
        else if (!strcmp(a, "--ubosize")) g_cfg.ubosize = atoi(NEXT());
        else if (!strcmp(a, "--ubo")) g_cfg.ubo = NEXT();
        else if (!strcmp(a, "--stats")) g_cfg.stats = NEXT();
        else if (!strcmp(a, "--timestamps")) g_cfg.timestamps = 1;
        else if (!strcmp(a, "--dump")) {
            if (g_cfg.ndumps >= MAX_RT) die(3, "too many output dumps (max %d)", MAX_RT);
            g_cfg.dumps[g_cfg.ndumps++] = NEXT();
        }
        else if (!strcmp(a, "--valid-comps")) g_cfg.validComps = atoi(NEXT());
        else if (!strcmp(a, "--device")) g_device_index = atoi(NEXT());
        else if (!strcmp(a, "--tex")) {
            if (g_cfg.ntex >= MAX_SET1) die(3, "too many sampled bindings (max %d)", MAX_SET1);
            parse_tex(&g_cfg.tex[g_cfg.ntex++], NEXT(), 0);
        } else if (!strcmp(a, "--sto")) {
            if (g_cfg.nsto >= MAX_SET2) die(3, "too many storage bindings (max %d)", MAX_SET2);
            parse_tex(&g_cfg.sto[g_cfg.nsto++], NEXT(), 1);
        } else die(2, "unknown argument %s", a);
#undef NEXT
    }
    if (g_cfg.validComps <= 0 || g_cfg.validComps > 4) g_cfg.validComps = 4;
    g_validComps = g_cfg.validComps;
    if (!g_cfg.cs && (!g_cfg.vs || !g_cfg.ps || !g_cfg.evs || !g_cfg.eps))
        die(2, "graphics run needs --vs --evs --ps --eps");
    if (g_cfg.cs && !g_cfg.ecs) die(2, "compute run needs --ecs");
    if (g_cfg.w <= 0 || g_cfg.h <= 0) die(2, "--w/--h required");
    if (!g_cfg.rtfmt && g_cfg.nrt == 0) die(2, "--rtformat or --rt required");
    if (g_cfg.nrt > 0 && !g_cfg.rtfmt) g_cfg.rtfmt = g_cfg.rt[0].fmt;
    if (g_cfg.ndumps > 0 && g_cfg.ndumps != (g_cfg.nrt > 0 ? g_cfg.nrt : 1))
        die(2, "number of --dump paths (%d) must match target count (%d)",
            g_cfg.ndumps, g_cfg.nrt > 0 ? g_cfg.nrt : 1);
    if (g_cfg.frames < 1) die(2, "--frames must be >= 1");
    if (g_cfg.cs && (g_cfg.gx <= 0 || g_cfg.gy <= 0 || g_cfg.gz <= 0))
        die(2, "compute run needs --gx/--gy/--gz >= 1");
}

int main(int argc, char **argv) {
    if (argc >= 1) g_prog = argv[0];
    if (argc < 2) {
        fprintf(stderr, "usage: vkexec self-check | vkexec run|compute ...\n");
        return 2;
    }
    if (!strcmp(argv[1], "self-check")) return self_check();
    if (strcmp(argv[1], "run") && strcmp(argv[1], "compute")) {
        fprintf(stderr, "usage: vkexec self-check | vkexec run|compute ...\n");
        return 2;
    }
    int is_compute = !strcmp(argv[1], "compute");
    parse_args(argc - 2, argv + 2);

    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "harness-vkexec",
        .apiVersion = VK_API_VERSION_1_3,
    };
    VkInstanceCreateInfo ci = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &app,
    };
    VkInstance inst;
    VKCHECK(vkCreateInstance(&ci, 0, &inst));
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(inst, &n, 0);
    if (n == 0) die(4, "no Vulkan physical devices");
    VkPhysicalDevice *devs = xmalloc(n * sizeof(VkPhysicalDevice));
    vkEnumeratePhysicalDevices(inst, &n, devs);
    if (g_device_index < 0 || g_device_index >= (int)n)
        die(4, "device index %d out of range (%u devices)", g_device_index, n);
    VkPhysicalDevice pd = devs[g_device_index];

    uint32_t qn = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, 0);
    VkQueueFamilyProperties *qp = xmalloc(qn * sizeof(VkQueueFamilyProperties));
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, qp);
    uint32_t qfam = UINT32_MAX;
    VkQueueFlags want = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT;
    for (uint32_t i = 0; i < qn; i++)
        if ((qp[i].queueFlags & want) == want) { qfam = i; break; }
    if (qfam == UINT32_MAX)
        for (uint32_t i = 0; i < qn; i++)
            if (qp[i].queueFlags &
                (is_compute ? VK_QUEUE_COMPUTE_BIT : VK_QUEUE_GRAPHICS_BIT)) {
                qfam = i;
                break;
            }
    if (qfam == UINT32_MAX) die(4, "no suitable queue family");

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex = qfam, .queueCount = 1, .pQueuePriorities = &prio,
    };
    VkDeviceCreateInfo dci = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci,
    };
    VkDevice dev;
    VKCHECK(vkCreateDevice(pd, &dci, 0, &dev));
    VkQueue queue;
    vkGetDeviceQueue(dev, qfam, 0, &queue);
    VkPhysicalDeviceProperties pd_properties;
    vkGetPhysicalDeviceProperties(pd, &pd_properties);
    // timestampValidBits is authoritative for the selected queue family.
    // timestampComputeAndGraphics guarantees support across all graphics and
    // compute queues when true; when false, an individual queue can still
    // expose timestamps through a non-zero timestampValidBits value.
    g_cfg.timestampValidBits = qp[qfam].timestampValidBits;
    g_cfg.timestampPeriodNs = (double)pd_properties.limits.timestampPeriod;

    VkCommandPoolCreateInfo pci = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
        .queueFamilyIndex = qfam,
    };
    VkCommandPool pool;
    VKCHECK(vkCreateCommandPool(dev, &pci, 0, &pool));

    do_run(pd, dev, qfam, queue, pool, &g_cfg);

    vkDestroyCommandPool(dev, pool, 0);
    vkDestroyDevice(dev, 0);
    free(qp);
    free(devs);
    vkDestroyInstance(inst, 0);
    return 0;
}
