/* SPDX-License-Identifier: Apache-2.0 */
/* Real vkr image/memory code with a fake driver table: when is LINEAR proven? */
#include "venus/vkr_image.c"
#undef VKR_IMAGE_C
#include "venus/vkr_device_memory.c"
#include <sys/mman.h>
#define CHECK(x)                                                                                      \
    do {                                                                                              \
        if (!(x)) {                                                                                   \
            printf("FAIL %d %s\n", __LINE__, #x);                                                     \
            return 1;                                                                                 \
        }                                                                                             \
    } while (0)
static uint64_t drv_mod;
static VkDeviceSize drv_pitch = 5120, drv_off;
static VkResult drv_res;
static int asked;
static VKAPI_ATTR VkResult VKAPI_CALL mod_props(VkDevice d, VkImage i,
                                                VkImageDrmFormatModifierPropertiesEXT *p)
{
    (void)d;
    (void)i;
    asked++;
    p->drmFormatModifier = drv_mod;
    return drv_res;
}
static VKAPI_ATTR void VKAPI_CALL sub_layout(VkDevice d, VkImage i, const VkImageSubresource *s,
                                             VkSubresourceLayout *l)
{
    (void)d;
    (void)i;
    if (s->aspectMask != VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT)
        abort();
    l->rowPitch = drv_pitch;
    l->offset = drv_off;
}
int main(void)
{
    struct vkr_device *dev = calloc(1, sizeof(*dev));
    CHECK(dev);
    dev->proc_table.GetImageDrmFormatModifierPropertiesEXT = mod_props;
    dev->proc_table.GetImageSubresourceLayout = sub_layout;
    uint64_t mods[2] = {0, 1};
    VkImageDrmFormatModifierListCreateInfoEXT list = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT,
        .drmFormatModifierCount = 1,
        .pDrmFormatModifiers = mods};
    const VkImageCreateInfo good = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                                    .pNext = &list,
                                    .imageType = VK_IMAGE_TYPE_2D,
                                    .format = VK_FORMAT_B8G8R8A8_UNORM,
                                    .extent = {1280, 688, 1},
                                    .mipLevels = 1,
                                    .arrayLayers = 1,
                                    .samples = 1,
                                    .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT};
#define PROVEN(info)                                                                                  \
    ({                                                                                                \
        struct vkr_image img = {0};                                                                   \
        vkr_image_record_linear_layout(dev, &img, &(info));                                           \
        img.linear.proven;                                                                            \
    })
    unsetenv("GB_ANDROID_IMAGE_LINEAR_PROOF_V1");
    CHECK(!PROVEN(good) && asked == 0);
    setenv("GB_ANDROID_IMAGE_LINEAR_PROOF_V1", "1", 1);
    CHECK(!PROVEN(good) && asked == 0);
    setenv("GB_ANDROID_IMAGE_LINEAR_PROOF_V1", "venus-dedicated-linear-v1", 1);
    struct vkr_image img = {0};
    vkr_image_record_linear_layout(dev, &img, &good);
    CHECK(img.linear.proven && img.linear.width == 1280 && img.linear.height == 688 &&
          img.linear.row_pitch == 5120 && img.linear.offset == 0);
    VkImageCreateInfo x = good;
    x.tiling = VK_IMAGE_TILING_OPTIMAL;
    CHECK(!PROVEN(x));
    x = good;
    x.pNext = NULL;
    CHECK(!PROVEN(x));
    x = good;
    x.format = VK_FORMAT_R5G6B5_UNORM_PACK16;
    CHECK(!PROVEN(x));
    x = good;
    x.arrayLayers = 2;
    CHECK(!PROVEN(x));
    x = good;
    x.mipLevels = 2;
    CHECK(!PROVEN(x));
    x = good;
    x.samples = 4;
    CHECK(!PROVEN(x));
    x = good;
    x.flags = VK_IMAGE_CREATE_ALIAS_BIT;
    CHECK(PROVEN(x));
    x.flags |= VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | VK_IMAGE_CREATE_EXTENDED_USAGE_BIT;
    CHECK(PROVEN(x));
    x = good;
    x.flags = VK_IMAGE_CREATE_PROTECTED_BIT;
    CHECK(!PROVEN(x));
    x.flags = VK_IMAGE_CREATE_SPARSE_BINDING_BIT;
    CHECK(!PROVEN(x));
    x.flags = VK_IMAGE_CREATE_DISJOINT_BIT;
    CHECK(!PROVEN(x));
    list.drmFormatModifierCount = 2;
    CHECK(!PROVEN(good));
    list.drmFormatModifierCount = 1;
    mods[0] = 1;
    CHECK(!PROVEN(good));
    mods[0] = 0;
    drv_mod = 1;
    CHECK(!PROVEN(good));
    drv_mod = 0;
    drv_res = VK_ERROR_OUT_OF_HOST_MEMORY;
    CHECK(!PROVEN(good));
    drv_res = 0;
    drv_pitch = 5119;
    CHECK(!PROVEN(good));
    drv_pitch = 5120;
    dev->proc_table.GetImageDrmFormatModifierPropertiesEXT = NULL;
    CHECK(!PROVEN(good));
    /* export: the record travels with a dma-buf, and only then */
    struct vkr_physical_device *pd = calloc(1, sizeof(*pd));
    CHECK(pd);
    dev->physical_device = pd;
    struct vkr_device_memory mem = {.device = dev,
                                    .valid_fd_types = 1 << VIRGL_RESOURCE_FD_DMABUF,
                                    .udmabuf_fd = memfd_create("m", 0),
                                    .linear = img.linear};
    CHECK(!ftruncate(mem.udmabuf_fd, 1 << 22));
    struct virgl_context_blob blob;
    memset(&blob, 0xff, sizeof(blob));
    CHECK(vkr_device_memory_export_blob(&mem, 1 << 22, VIRGL_RENDERER_BLOB_FLAG_USE_SHAREABLE, &blob));
    CHECK(blob.type == VIRGL_RESOURCE_FD_DMABUF && blob.vulkan_info.linear.proven &&
          blob.vulkan_info.linear.row_pitch == 5120 && !blob.vulkan_info.allocation_size);
    close(blob.u.fd);
    mem.valid_fd_types = 1 << VIRGL_RESOURCE_FD_OPAQUE;
    mem.exported = false;
    memset(&blob, 0xff, sizeof(blob));
    CHECK(vkr_device_memory_export_blob(&mem, 1 << 22, VIRGL_RENDERER_BLOB_FLAG_USE_SHAREABLE, &blob));
    CHECK(blob.type == VIRGL_RESOURCE_FD_OPAQUE && !blob.vulkan_info.linear.proven);
    close(blob.u.fd);
    CHECK(close(mem.udmabuf_fd) == 0);
    free(pd);
    free(dev);
    puts("PASS linear_layout_proof");
    return 0;
}
