/* SPDX-License-Identifier: Apache-2.0
 * Real GLES decoder and readback. The guest does not recreate its objects
 * after the injected reset. The moving red marker detects stale frames.
 */
#include <errno.h>
#include <check.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include "pipe/p_defines.h"
#include "pipe/p_format.h"
#include "util/u_memory.h"
#include "virglrenderer.h"
#include "virgl_protocol.h"
#include "testvirgl.h"
#include "testvirgl_encode.h"
void e2e_fault(const char *);
void e2e_clean(void);
void e2e_recovered(void);
void e2e_gpu(int);
void e2e_lost(void);
unsigned e2e_slots(void);
void e2e_prove(uint32_t, uint32_t);
#define INVALID 0x00ffffffffffffffull
static struct virgl_context c;
static struct virgl_resource fb, red, vbo;
static int H = 1, bad;
struct vtx {
    float p[4], t[4];
};
static const struct vtx tri[3] = {
    {{-1, -1, 0, 1}, {0, 0, 0, 1}}, {{3, -1, 0, 1}, {2, 0, 0, 1}}, {{-1, 3, 0, 1}, {0, 2, 0, 1}}};
static void dw(uint32_t v) { c.cbuf->buf[c.cbuf->cdw++] = v; }
static int flush(void)
{
    int r = virgl_renderer_submit_cmd(c.cbuf->buf, c.ctx_id, c.cbuf->cdw);
    c.cbuf->cdw = 0;
    return r;
}
static void setup(void)
{
    extern int context_flags;
    context_flags = VIRGL_RENDERER_USE_EGL | VIRGL_RENDERER_USE_SURFACELESS | VIRGL_RENDERER_USE_GLES;
    ck_assert_int_eq(testvirgl_init_ctx_cmdbuf(&c), 0);
    testvirgl_create_backed_simple_2d_res(&fb, 1, 32, 32);
    virgl_renderer_ctx_attach_resource(c.ctx_id, 1);
    testvirgl_create_backed_simple_2d_res(&red, 2, 32, 32);
    virgl_renderer_ctx_attach_resource(c.ctx_id, 2);
    testvirgl_create_backed_simple_buffer(&vbo, 3, sizeof(tri), PIPE_BIND_VERTEX_BUFFER);
    virgl_renderer_ctx_attach_resource(c.ctx_id, 3);
    uint32_t *p = red.iovs[0].iov_base;
    for (int i = 0; i < 32 * 32; i++)
        p[i] = 0xffff0000u;
    struct virgl_box b = {0, 0, 0, 32, 32, 1};
    ck_assert_int_eq(virgl_renderer_transfer_write_iov(2, c.ctx_id, 0, 0, 0, &b, 0, NULL, 0), 0);
    static struct virgl_surface s;
    s.base.format = PIPE_FORMAT_B8G8R8X8_UNORM;
    s.handle = H++;
    s.base.texture = &fb.base;
    virgl_encoder_create_surface(&c, s.handle, &fb, &s.base);
    struct pipe_framebuffer_state f = {0};
    f.nr_cbufs = 1;
    f.cbufs[0] = &s.base;
    virgl_encoder_set_framebuffer_state(&c, &f);
    struct pipe_vertex_element ve[2];
    memset(ve, 0, sizeof(ve));
    ve[0].src_format = ve[1].src_format = PIPE_FORMAT_R32G32B32A32_FLOAT;
    ve[1].src_offset = 16;
    int h = H++;
    virgl_encoder_create_vertex_elements(&c, h, 2, ve);
    virgl_encode_bind_object(&c, h, VIRGL_OBJECT_VERTEX_ELEMENTS);
    struct virgl_box vb = {0, 0, 0, sizeof(tri), 1, 1};
    virgl_encoder_inline_write(&c, &vbo, 0, 0, (struct pipe_box *)&vb, &tri, vb.w, 0);
    struct pipe_vertex_buffer v = {0};
    v.stride = sizeof(struct vtx);
    v.buffer = &vbo.base;
    virgl_encoder_set_vertex_buffers(&c, 1, &v);
    struct pipe_shader_state st;
    memset(&st, 0, sizeof(st));
    int vs = H++, fs = H++;
    virgl_encode_shader_state(
        &c, vs, PIPE_SHADER_VERTEX, &st,
        "VERT\nDCL IN[0]\nDCL IN[1]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\n  0: MOV OUT[1], "
        "IN[1]\n  1: MOV OUT[0], IN[0]\n  2: END\n");
    virgl_encode_bind_shader(&c, vs, PIPE_SHADER_VERTEX);
    virgl_encode_shader_state(
        &c, fs, PIPE_SHADER_FRAGMENT, &st,
        "FRAG\nDCL IN[0], GENERIC[0], PERSPECTIVE\nDCL OUT[0], COLOR\nDCL SAMP[0]\nDCL SVIEW[0], 2D, "
        "FLOAT\n  0: TEX OUT[0], IN[0], SAMP[0], 2D\n  1: END\n");
    virgl_encode_bind_shader(&c, fs, PIPE_SHADER_FRAGMENT);
    uint32_t hs[PIPE_SHADER_TYPES] = {0};
    hs[PIPE_SHADER_VERTEX] = vs;
    hs[PIPE_SHADER_FRAGMENT] = fs;
    virgl_encode_link_shader(&c, hs);
    struct pipe_blend_state bl;
    memset(&bl, 0, sizeof(bl));
    bl.rt[0].colormask = PIPE_MASK_RGBA;
    h = H++;
    virgl_encode_blend_state(&c, h, &bl);
    virgl_encode_bind_object(&c, h, VIRGL_OBJECT_BLEND);
    struct pipe_depth_stencil_alpha_state d;
    memset(&d, 0, sizeof(d));
    h = H++;
    virgl_encode_dsa_state(&c, h, &d);
    virgl_encode_bind_object(&c, h, VIRGL_OBJECT_DSA);
    struct pipe_rasterizer_state r;
    memset(&r, 0, sizeof(r));
    r.half_pixel_center = r.bottom_edge_rule = r.depth_clip = 1;
    h = H++;
    virgl_encode_rasterizer_state(&c, h, &r);
    virgl_encode_bind_object(&c, h, VIRGL_OBJECT_RASTERIZER);
    struct pipe_viewport_state vp;
    memset(&vp, 0, sizeof(vp));
    vp.scale[0] = vp.scale[1] = vp.translate[0] = vp.translate[1] = 16;
    vp.scale[2] = vp.translate[2] = .5;
    virgl_encoder_set_viewport_states(&c, 0, 1, &vp);
    struct pipe_sampler_state sa;
    memset(&sa, 0, sizeof(sa));
    sa.wrap_s = sa.wrap_t = sa.wrap_r = PIPE_TEX_WRAP_CLAMP_TO_EDGE;
    sa.min_mip_filter = PIPE_TEX_MIPFILTER_NONE;
    uint32_t sh = H++;
    virgl_encode_sampler_state(&c, sh, &sa);
    virgl_encode_bind_sampler_states(&c, PIPE_SHADER_FRAGMENT, 0, 1, &sh);
    int e = flush();
    if (e) {
        printf("setup failed %d\n", e);
        exit(2);
    }
}
struct client {
    struct virgl_resource res;
    int view;
};
/* What the guest compositor sends for one new wl_buffer. */
static void import_window(struct client *k, int handle, uint64_t mod, int prove)
{
    int fd = memfd_create("client", MFD_CLOEXEC);
    if (ftruncate(fd, 8192))
        exit(2);
    struct virgl_renderer_resource_import_blob_args a = {handle, VIRGL_RENDERER_BLOB_MEM_HOST3D,
                                                         VIRGL_RENDERER_BLOB_FD_TYPE_DMABUF, fd, 8192};
    if (virgl_renderer_resource_import_blob(&a))
        exit(2);
    if (prove)
        e2e_prove(handle, prove);
    virgl_renderer_ctx_attach_resource(c.ctx_id, handle);
    k->res.handle = handle;
    k->view = H++;
    dw(VIRGL_CMD0(VIRGL_CCMD_PIPE_RESOURCE_SET_TYPE, 0, VIRGL_PIPE_RES_SET_TYPE_SIZE(1)));
    dw(handle);
    dw(PIPE_FORMAT_B8G8R8X8_UNORM);
    dw(PIPE_BIND_SAMPLER_VIEW);
    dw(32);
    dw(32);
    dw(0);
    dw((uint32_t)mod);
    dw(mod >> 32);
    dw(256);
    dw(0);
    struct pipe_sampler_view v;
    memset(&v, 0, sizeof(v));
    v.format = PIPE_FORMAT_B8G8R8X8_UNORM | (PIPE_TEXTURE_2D << 24);
    v.swizzle_g = 1;
    v.swizzle_b = 2;
    v.swizzle_a = 3;
    virgl_encode_sampler_view(&c, k->view, &k->res, &v);
    ck_assert_int_eq(flush(), 0);
}
static void drop(struct client *k)
{
    virgl_encode_delete_object(&c, k->view, VIRGL_OBJECT_SAMPLER_VIEW);
    struct virgl_sampler_view *none[1] = {0};
    virgl_encode_set_sampler_views(&c, PIPE_SHADER_FRAGMENT, 0, 1, none);
    ck_assert_int_eq(flush(), 0);
    virgl_renderer_ctx_detach_resource(c.ctx_id, k->res.handle);
    virgl_renderer_resource_unref(k->res.handle);
}
/* One compositor frame in one command buffer: clear blue, draw this client,
 * then copy another client's red 8x8 corner. */
static const char *name(uint32_t p)
{
    p &= 0xffffff;
    return p == 0x0000ff   ? "blue"
           : p == 0x00ff00 ? "client"
           : p == 0xff0000 ? "other"
           : p == 0        ? "nothing"
                           : "?";
}
static void frame(const char *what, struct client *k, const char *want_client, const char *want_other)
{
    uint32_t *p = fb.iovs[0].iov_base;
    memset(p, 0, 32 * 32 * 4);
    struct virgl_box b = {0, 0, 0, 32, 32, 1};
    union pipe_color_union col = {.f = {0, 0, 1, 1}};
    virgl_encode_clear(&c, PIPE_CLEAR_COLOR0, &col, 0, 0);
    struct virgl_sampler_view sv = {.handle = k->view}, *svp = &sv;
    virgl_encode_set_sampler_views(&c, PIPE_SHADER_FRAGMENT, 0, 1, &svp);
    struct pipe_draw_info i;
    memset(&i, 0, sizeof(i));
    i.count = 3;
    i.mode = PIPE_PRIM_TRIANGLES;
    i.instance_count = 1;
    i.max_index = 2;
    virgl_encoder_draw_vbo(&c, &i);
    /* the other client moves every frame, so a stale screen is visible as such */
    static int n;
    int x = 8 * (n++ % 3);
    struct pipe_box rb = {.width = 8, .height = 8, .depth = 1};
    virgl_encode_resource_copy_region(&c, &fb, 0, x, 0, 0, &red, 0, &rb);
    int e = flush();
    ck_assert_int_eq(e, 0);
    ck_assert_int_eq(virgl_renderer_transfer_read_iov(1, c.ctx_id, 0, 0, 0, &b, 0, NULL, 0), 0);
    const char *cl = name(p[20 * 32 + 20]), *ot = name(p[2 * 32 + 2 + x]);
    int stale = !strcmp(ot, "nothing");
    for (int j = 0; j < 24; j += 8)
        if (j != x && !strcmp(name(p[2 * 32 + 2 + j]), "other"))
            stale = 1;
    if (stale)
        ot = "FROZEN";
    int ok = !strcmp(cl, want_client) && !strcmp(ot, want_other);
    bad |= !ok;
    printf("%-4s %-46s submit=%-3d this_client=%-8s other_client=%s\n", ok ? "ok" : "BAD", what, e, cl,
           ot);
}
#include <dirent.h>
static int fds(void)
{
    int n = 0;
    DIR *d = opendir("/proc/self/fd");
    while (readdir(d))
        n++;
    closedir(d);
    return n;
}
static void lg(enum virgl_log_level_flags l, const char *m, void *u)
{
    (void)l;
    (void)u;
    if (getenv("LOG"))
        fprintf(stderr, "%s", m);
}
int main(int argc, char **argv)
{
    int fd0 = 0;
    virgl_set_log_callback(lg, NULL, NULL);
    setenv("VIRGL_LOG_LEVEL", "debug", 0);
    setenv("GB_ANDROID_IMAGE_BRIDGE_V1", "diagnostic-linear-v1", 1);
    ck_assert_int_eq(argc, 2);
    const char *m = argv[1];
    e2e_gpu(1);
    setup();
    fd0 = fds();
    struct client a = {0}, b = {0}, many[17] = {0};
    if (!strcmp(m, "healthy")) {
        import_window(&a, 10, 0, 0);
        frame("explicit LINEAR", &a, "client", "other");
        frame("second frame", &a, "client", "other");
        drop(&a);
    } else if (!strcmp(m, "invalid")) {
        import_window(&a, 10, 0, 0);
        frame("before resize", &a, "client", "other");
        import_window(&b, 11, INVALID, 0);
        frame("resized buffer, INVALID, no proof", &b, "blue", "other");
        frame("old buffer again", &a, "client", "other");
        drop(&a);
        drop(&b);
    } else if (!strcmp(m, "proof")) {
        import_window(&a, 10, INVALID, 256);
        frame("INVALID with matching host proof", &a, "client", "other");
        import_window(&b, 11, INVALID, 512);
        frame("INVALID with other pitch in proof", &b, "blue", "other");
        drop(&a);
        drop(&b);
    } else if (!strcmp(m, "exhaustion")) {
        for (int i = 0; i < 16; i++)
            import_window(&many[i], 20 + i, 0, 0);
        import_window(&many[16], 50, 0, 0);
        frame("17th buffer while 16 are alive", &many[16], "blue", "other");
        frame("an older window meanwhile", &many[3], "client", "other");
        drop(&many[0]);
        frame("17th buffer after one was released", &many[16], "client", "other");
        for (int i = 1; i < 17; i++)
            drop(&many[i]);
    } else if (!strcmp(m, "late")) {
        import_window(&a, 10, 0, 0);
        import_window(&b, 11, 0, 0);
        frame("healthy", &a, "client", "other");
        e2e_gpu(0);
        frame("copy still running (suspend)", &a, "blue", "other");
        e2e_gpu(1);
        frame("after resume", &a, "client", "other");
        drop(&a);
        drop(&b);
    } else if (!strcmp(m, "lost")) {
        import_window(&a, 10, 0, 0);
        frame("healthy", &a, "client", "other");
        e2e_lost();
        frame("bridge device lost", &a, "blue", "other");
        e2e_gpu(1);
        import_window(&b, 11, 0, 0);
        frame("client's new buffer", &b, "client", "other");
        drop(&a);
        drop(&b);
    } else if (!strcmp(m, "subcontext_bind")) {
        import_window(&a, 10, 0, 0);
        frame("original subcontext", &a, "client", "other");
        e2e_fault(m);
        /* Lose the display *inside* a command buffer. The next command
         * must still find subcontext 0 with its original objects intact. */
        virgl_encoder_create_sub_ctx(&c, 7);
        virgl_encoder_set_sub_ctx(&c, 0);
        frame("returned to original subcontext", &a, "client", "other");
        e2e_recovered();
        virgl_encoder_set_sub_ctx(&c, 7);
        virgl_encoder_destroy_sub_ctx(&c, 7);
        frame("subcontext 7 released", &a, "client", "other");
        drop(&a);
    } else if (!strcmp(m, "wake_cycles")) {
        import_window(&a, 10, 0, 0);
        frame("before repeated resets", &a, "client", "other");
        for (int i = 0; i < 8; i++) {
            e2e_fault((i % 2) ? "egl_lost" : "dead_context");
            frame("after repeated reset", &a, "client", "other");
            e2e_recovered();
            ck_assert_int_eq(e2e_slots(), 1);
        }
        drop(&a);
    } else if (!strcmp(m, "egl_lost") || !strcmp(m, "dead_context") || !strcmp(m, "reset_status") ||
               !strcmp(m, "recreate_retry") || !strcmp(m, "wake_pending") ||
               !strcmp(m, "lost_during_import")) {
        import_window(&a, 10, 0, 0);
        frame("before context loss", &a, "client", "other");
        if (!strcmp(m, "wake_pending")) {
            e2e_gpu(0);
            frame("outstanding Vulkan copy", &a, "blue", "other");
        }
        e2e_fault(m);
        if (!strcmp(m, "recreate_retry")) {
            /* Failure while binding a child must leave no half-published group. */
            union pipe_color_union col = {.f = {0, 0, 1, 1}};
            virgl_encode_clear(&c, PIPE_CLEAR_COLOR0, &col, 0, 0);
            ck_assert_int_eq(flush(), EAGAIN);
            ck_assert_int_eq(e2e_slots(), 0);
        }
        if (!strcmp(m, "lost_during_import"))
            import_window(&b, 11, 0, 0);
        if (!strcmp(m, "wake_pending")) {
            frame("resumed before copy completed", &a, "blue", "other");
            ck_assert_int_eq(e2e_slots(), 1);
            e2e_gpu(1);
        }
        frame("first restored frame", &a, "client", "other");
        frame("red marker advanced again", &a, "client", "other");
        if (!strcmp(m, "lost_during_import")) {
            frame("new client after EGLImage failure", &b, "client", "other");
            drop(&b);
        }
        e2e_recovered();
        drop(&a);
    } else
        return 2;
    e2e_clean();
    int left = fds() - fd0;
    int leak = e2e_slots() || left;
    bad |= leak;
    printf("%-4s after closing every client: %u slots, %d fds left\n", leak ? "BAD" : "ok",
           e2e_slots(), left);
    testvirgl_destroy_backed_res(&fb);
    testvirgl_destroy_backed_res(&red);
    testvirgl_destroy_backed_res(&vbo);
    testvirgl_fini_ctx_cmdbuf(&c);
    printf("%s %s\n", bad ? "FAIL" : "PASS", m);
    return bad;
}
