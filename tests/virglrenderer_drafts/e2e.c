/* SPDX-License-Identifier: Apache-2.0
 * Portable two-client harness. decoder.inc comes from D93 and the patches.
 * GL calls are mocks. The optional Mesa suite draws and reads real pixels.
 */
#define _GNU_SOURCE
#include "mock_gpu.h"
#define HAVE_EPOXY_EGL_H 1
#define UNUSED __attribute__((unused))
#define TRACE_FUNC() ((void)0)
#define TRACE_SCOPE_SLOW(...) ((void)0)
#define VREND_DEBUG(flag, ctx, ...) ((void)mock_log(__VA_ARGS__))
#define vrend_printf mock_log
#define DRM_FORMAT_MOD_INVALID UINT64_C(0x00ffffffffffffff)
#define PIPE_SHADER_TYPES 6
#define PIPE_MAX_SHADER_IMAGES 8
#define PIPE_MAX_SHADER_SAMPLER_VIEWS 32
#define PIPE_MAX_COLOR_BUFS 8
#define VIRGL_ERROR_CTX_ILLEGAL_RESOURCE 1
#define EGL_CONTEXT_LOST 0x300e
#define EGL_BAD_CONTEXT 0x3006
#define EGL_BAD_ALLOC 0x3003
#define EGL_NO_SURFACE NULL
#define EGL_NO_CONTEXT NULL
#define EGL_NO_IMAGE_KHR NULL
#define EGL_EXTENSIONS 1
#define EGL_IMAGE_PRESERVED_KHR 2
#define EGL_TRUE 1
#define EGL_GL_COLORSPACE_KHR 3
#define EGL_GL_COLORSPACE_LINEAR_KHR 4
#define EGL_NATIVE_BUFFER_ANDROID 5
#define EGL_NONE 0
#define GL_VERSION 0x1f02
#define GL_CONTEXT_LOST 0x0507
#define GL_NO_ERROR 0
#define GL_TEXTURE_2D 0x0de1
#define GL_TEXTURE_BINDING_2D 0x8069
typedef int GLint, EGLint;
typedef unsigned GLenum;
typedef void *GLeglImageOES, *EGLImageKHR, *EGLContext, *virgl_gl_context, *virgl_renderer_gl_context;
typedef const void *(*PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)(const struct AHardwareBuffer *);

struct virgl_egl {
    bool gb_recovery;
    atomic_bool gb_lost;
    unsigned egl_display;
    void (*gb_destroy_image)(unsigned, void *);
    GLenum (*gb_reset_status)(void);
};
static struct virgl_egl display = {.gb_recovery = true, .egl_display = 1};
static struct virgl_egl *egl = &display;
struct virgl_resource_linear_layout {
    bool proven;
    unsigned width, height, row_pitch, offset;
};
struct virgl_resource {
    struct {
        struct virgl_resource_linear_layout linear;
    } vulkan_info;
};
struct vrend_renderer_resource_set_type_args {
    uint64_t modifier;
    unsigned width, height, plane_count, plane_strides[1], plane_offsets[1];
};
struct vrend_resource {
    void *gb_android_image, *egl_image;
    unsigned id;
    struct vrend_resource *gb_live;
};
struct vrend_sampler_view {
    struct vrend_resource *texture;
};
struct vrend_sub_context {
    struct vrend_sub_context *gb_live;
    virgl_gl_context gl_context, gb_candidate;
    void *prog;
    unsigned current_program_id, current_pipeline_id;
    struct {
        int num_views;
        struct vrend_sampler_view *views[PIPE_MAX_SHADER_SAMPLER_VIEWS];
    } views[PIPE_SHADER_TYPES];
    struct vrend_sampler_view image_views[PIPE_SHADER_TYPES][PIPE_MAX_SHADER_IMAGES];
    struct vrend_sampler_view *surf[PIPE_MAX_COLOR_BUFS], *zsurf;
};
struct vrend_context {
    int ctx_id;
    bool ctx_switch_pending, in_error;
    struct vrend_sub_context *sub, *sub0;
};
struct virgl_context {
    unsigned ctx_id;
};
struct vrend_decode_ctx {
    struct virgl_context base;
    struct vrend_context *grctx;
};
struct virgl_gl_ctx_param {
    bool shared;
    int major_ver, minor_ver;
};
#define LIST_FOR_EACH_ENTRY(v, list, field) for ((v) = *(list); (v); (v) = (v)->field)
static struct vrend_sub_context host, client;
static struct vrend_context root = {.sub = &host, .sub0 = &host};
static struct vrend_context compositor = {.ctx_id = 1, .sub = &client, .sub0 = &client};
static struct vrend_decode_ctx decoder = {{1}, &compositor};
static struct {
    struct vrend_context *current_ctx, *current_hw_ctx, *ctx0;
    struct vrend_resource *gb_resources;
    struct vrend_sub_context *gb_contexts;
    int gl_major_ver, gl_minor_ver;
    bool gb_rebuilding, gb_unsupported;
} vrend_state = {.ctx0 = &root, .gb_contexts = &host, .gl_major_ver = 3, .gl_minor_ver = 1};
static int contexts[64];
static bool destroyed[64];
static int created, disposed, image_count, image_destroyed, next_name;
static EGLContext current, dead, reset;
static int egl_error, egl_failure, image_failure, create_failure_at, bind_failure_at;
static unsigned gl_error, texture_binding, attachment;
static bool fail_storage, unsupported;
static int current_id(void)
{
    assert(current);
    return *(int *)current;
}
static void *create_context(int scanout, struct virgl_gl_ctx_param *p)
{
    assert(!scanout && p->major_ver == 3 && p->minor_ver == 1);
    if (p->shared)
        assert(current && !destroyed[current_id()]);
    if (created + 1 == create_failure_at) {
        create_failure_at = 0;
        return NULL;
    }
    assert(++created < 64);
    contexts[created] = created;
    return &contexts[created];
}
static void destroy_context(void *context)
{
    assert(context && context != current);
    int id = *(int *)context;
    assert(!destroyed[id]);
    destroyed[id] = true;
    disposed++;
}
static int eglMakeCurrent(unsigned d, void *draw, void *read, EGLContext context)
{
    assert(d == 1 && !draw && !read);
    if (context && (egl_failure || *(int *)context == bind_failure_at)) {
        egl_error = egl_failure ? egl_failure : EGL_BAD_CONTEXT;
        if (!egl_failure)
            bind_failure_at = 0;
        egl_failure = 0;
        return 0;
    }
    current = context;
    assert(!context || !destroyed[current_id()]);
    return 1;
}
static EGLContext eglGetCurrentContext(void) { return current; }
static const char *glGetString(GLenum which)
{
    assert(which == GL_VERSION);
    return current == dead ? NULL : "OpenGL ES 3.1";
}
static GLenum get_reset_status(void) { return current == reset ? GL_CONTEXT_LOST : GL_NO_ERROR; }
static int eglGetError(void)
{
    int value = egl_error;
    assert(value);
    egl_error = 0;
    return value;
}
static const char *virgl_egl_error_string(int code)
{
    return code == EGL_CONTEXT_LOST ? "lost" : "error";
}
static const char *eglQueryString(unsigned d, int what)
{
    assert(d == 1 && what == EGL_EXTENSIONS);
    return "EGL_ANDROID_image_native_buffer EGL_ANDROID_get_native_client_buffer";
}
static bool virgl_egl_has_extension_in_string(const char *s, const char *name)
{
    return strstr(s, name) != NULL;
}
static bool virgl_has_egl_khr_gl_colorspace(struct virgl_egl *d) { return d == egl; }
static const void *native_buffer(const struct AHardwareBuffer *b) { return b; }
static PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC eglGetProcAddress(const char *name)
{
    assert(!strcmp(name, "eglGetNativeClientBufferANDROID"));
    return native_buffer;
}
static void *eglCreateImageKHR(unsigned d, EGLContext c, int t, const void *b, const int *attrs)
{
    assert(current && d == 1 && !c && t == EGL_NATIVE_BUFFER_ANDROID && b && attrs);
    if (image_failure) {
        egl_error = image_failure;
        image_failure = 0;
        return NULL;
    }
    int *id = malloc(sizeof(*id));
    assert(id);
    *id = ++image_count;
    return id;
}
static void eglDestroyImageKHR(unsigned d, void *image)
{
    assert(d == 1 && image);
    image_destroyed++;
    free(image);
}
static void glGetIntegerv(GLenum target, int *value)
{
    assert(target == GL_TEXTURE_BINDING_2D);
    *value = (int)texture_binding;
}
static void glBindTexture(GLenum target, unsigned id)
{
    assert(current && target == GL_TEXTURE_2D);
    texture_binding = id;
}
static void glFinish(void) { assert(current && current != dead); }
static void glEGLImageTargetTexture2DOES(GLenum target, void *image)
{
    assert(target == GL_TEXTURE_2D && texture_binding && image);
    attachment = *(int *)image;
}
static GLenum glGetError(void)
{
    GLenum code = gl_error;
    gl_error = 0;
    return code;
}
static int virgl_egl_make_context_current(struct virgl_egl *, virgl_gl_context);
static int make_current(void *ctx) { return virgl_egl_make_context_current(egl, ctx); }
static const struct {
    void *(*create_gl_context)(int, struct virgl_gl_ctx_param *);
    void (*destroy_gl_context)(void *);
    int (*make_current)(void *);
} callbacks = {create_context, destroy_context, make_current}, *vrend_clicbs = &callbacks;
static bool gb_can_rebuild(void) { return !unsupported; }
static void vrend_blitter_abandon(void) {}
static void vrend_free_programs(struct vrend_sub_context *sub) { assert(sub); }
static bool gb_reset_resource(struct vrend_resource *res)
{
    assert(!res->egl_image);
    if (fail_storage) {
        fail_storage = false;
        return false;
    }
    res->id = ++next_name;
    return true;
}
static bool gb_restore_sub(struct vrend_sub_context *sub) { return !make_current(sub->gl_context); }
static void vrend_report_buffer_error(struct vrend_context *ctx, uint32_t ignored)
{
    (void)ignored;
    ctx->in_error = true;
}
static void vrend_report_context_error(struct vrend_context *ctx, int code, unsigned id)
{
    (void)code;
    vrend_report_buffer_error(ctx, id);
}
static void gb_android_renderer_failure(const char *s, unsigned id, int e, bool has_sub, bool switched)
{
    assert(s && id && e && has_sub && switched);
}
static const char *vrend_get_comand_name(unsigned cmd) { return cmd == 0 ? "draw" : "other"; }
enum { DRAW, OTHER, INVALID_COMMAND, VIRGL_MAX_COMMANDS };
typedef int (*dispatch)(struct vrend_context *, const uint32_t *, unsigned);
static dispatch decode_table[VIRGL_MAX_COMMANDS];
#include "decoder.inc"

struct window {
    struct vrend_resource resource;
    struct vrend_sampler_view view;
};
static unsigned other_frame, rendered;
static int draw(struct vrend_context *ctx, const uint32_t *buf, unsigned len)
{
    assert(!len && *buf == DRAW && current == client.gl_context && current != dead);
    assert(gb_android_framebuffer_writable(ctx));
    bool active = false;
    int result = gb_android_shader_reads(ctx, &active);
    if (!result) {
        assert(active);
        struct vrend_resource *res = ctx->sub->views[0].views[0]->texture;
        struct gb_android_bridge *bridge = res->gb_android_image;
        assert(bridge->image && bridge->image->copied && !bridge->image->pending && res->egl_image);
        rendered++;
    }
    return result;
}
static int other(struct vrend_context *ctx, const uint32_t *buf, unsigned len)
{
    assert(ctx && !ctx->in_error && !len && *buf == OTHER && current == client.gl_context);
    other_frame++;
    return 0;
}
static int invalid(struct vrend_context *ctx, const uint32_t *buf, unsigned len)
{
    assert(ctx && !len && *buf == INVALID_COMMAND);
    return EINVAL;
}
static void open_window(struct window *w, uint64_t modifier, unsigned proof)
{
    struct virgl_resource res = {.vulkan_info.linear = {proof != 0, 32, 32, proof, 0}};
    struct vrend_renderer_resource_set_type_args args = {modifier, 32, 32, 1, {256}, {0}};
    int fd = source_fd();
    struct vrend_resource *r = &w->resource;
    r->id = ++next_name;
    r->gb_android_image = virgl_egl_android_bridge_open(
        32, 32, 0x34325241, gb_android_effective_modifier(&res, &args), 1, fd, 256, 0);
    assert(r->gb_android_image && close(fd) == 0);
    r->gb_live = vrend_state.gb_resources;
    vrend_state.gb_resources = r;
    w->view.texture = r;
    int rc = gb_android_resource_read(&compositor, r);
    assert(!rc || rc == EAGAIN);
}
static void close_window(struct window *w)
{
    struct vrend_resource *r = &w->resource;
    struct vrend_resource **next = &vrend_state.gb_resources;
    while (*next != r) {
        assert(*next);
        next = &(*next)->gb_live;
    }
    *next = r->gb_live;
    if (r->egl_image)
        virgl_egl_image_destroy(egl, r->egl_image);
    virgl_egl_android_bridge_destroy(r->gb_android_image);
    *w = (struct window){0};
}
static int submit_frame(struct window *w)
{
    client.views[0].num_views = 1;
    client.views[0].views[0] = &w->view;
    const uint32_t batch[] = {DRAW, OTHER};
    return vrend_decode_ctx_submit_cmd(&decoder.base, batch, sizeof(batch));
}
static void frame(struct window *w, bool visible)
{
    unsigned before = other_frame, drawn = rendered;
    assert(submit_frame(w) == 0);
    assert(!compositor.in_error && other_frame == before + 1);
    assert(rendered == drawn + (unsigned)visible);
}
static void inject_loss(void)
{
    assert(!make_current(NULL));
    egl_failure = EGL_CONTEXT_LOST;
}
int main(int argc, char **argv)
{
    assert(argc == 2);
    const char *mode = argv[1];
    assert(!setenv("GB_ANDROID_IMAGE_BRIDGE_V1", "diagnostic-linear-v1", 1));
    successful_imports = true;
    unsigned start = fd_count();
    struct virgl_gl_ctx_param p = {.major_ver = 3, .minor_ver = 1};
    host.gb_live = &client;
    host.gl_context = create_context(0, &p);
    assert(!make_current(host.gl_context));
    p.shared = true;
    client.gl_context = create_context(0, &p);
    egl->gb_reset_status = get_reset_status;
    decode_table[DRAW] = draw;
    decode_table[OTHER] = other;
    decode_table[INVALID_COMMAND] = invalid;
    struct window a = {0}, b = {0}, extra[16] = {0};
    open_window(&a, !strcmp(mode, "proof") ? DRM_FORMAT_MOD_INVALID : 0,
                !strcmp(mode, "proof") ? 256 : 0);
    frame(&a, true);
    if (!strcmp(mode, "healthy")) {
        frame(&a, true);
    } else if (!strcmp(mode, "invalid") || !strcmp(mode, "proof")) {
        open_window(&b, DRM_FORMAT_MOD_INVALID, !strcmp(mode, "proof") ? 512 : 0);
        frame(&b, false);
        frame(&a, true);
        close_window(&b);
    } else if (!strcmp(mode, "exhaustion")) {
        for (int i = 0; i < 16; i++)
            open_window(&extra[i], 0, 0);
        assert(atomic_load(&gb_image_slots) == 16);
        frame(&extra[15], false);
        frame(&extra[3], true);
        close_window(&extra[0]);
        frame(&extra[15], true);
        for (int i = 1; i < 16; i++)
            close_window(&extra[i]);
    } else if (!strcmp(mode, "late")) {
        gpu_done = false;
        frame(&a, false);
        gpu_done = true;
        frame(&a, true);
    } else if (!strcmp(mode, "lost")) {
        gpu_lost = true;
        frame(&a, false);
        gpu_lost = false;
        open_window(&b, 0, 0);
        frame(&b, true);
        close_window(&b);
    } else if (!strcmp(mode, "egl_alloc_retry")) {
        image_failure = EGL_BAD_ALLOC;
        open_window(&b, 0, 0);
        assert(!b.resource.egl_image && !vrend_context_lost() && created == 2);
        frame(&a, true);
        frame(&b, true);
        assert(b.resource.egl_image && created == 2 && image_count == 2);
        close_window(&b);
    } else if (!strcmp(mode, "unsupported_state")) {
        unsupported = true;
        inject_loss();
        for (unsigned i = 0; i < 2; i++) {
            assert(submit_frame(&a) == EAGAIN && vrend_state.gb_unsupported);
            assert(created == 2 && !disposed && image_destroyed == 1);
            assert(vrend_context_lost() && !compositor.in_error && !atomic_load(&gb_image_slots));
        }
        unsupported = false;
        frame(&a, true);
        assert(!vrend_state.gb_unsupported && created == 4 && disposed == 2);
    } else if (!strcmp(mode, "wake_cycles")) {
        for (int i = 0; i < 8; i++) {
            if (i % 2)
                inject_loss();
            else
                dead = client.gl_context;
            frame(&a, true);
            assert(!vrend_context_lost() && atomic_load(&gb_image_slots) == 1);
            assert(image_destroyed == i + 1 && disposed == 2 * (i + 1));
        }
    } else if (!strcmp(mode, "opt_out")) {
        egl->gb_recovery = false;
        assert(!make_current(NULL));
        egl_failure = EGL_CONTEXT_LOST;
        assert(make_current(client.gl_context) < 0 && !virgl_egl_context_lost(egl));
        assert(!make_current(client.gl_context));
        frame(&a, true);
        assert(created == 2 && !disposed && image_count == 1);
    } else if (!strcmp(mode, "five_textures")) {
        for (int i = 0; i < 4; i++) {
            open_window(&extra[i], 0, 0);
            client.views[1].views[i] = &extra[i].view;
        }
        client.views[1].views[4] = &a.view;
        client.views[1].num_views = 5;
        unsigned n = submits;
        frame(&a, true);
        assert(submits == n + 5);
        for (int i = 0; i < 4; i++)
            close_window(&extra[i]);
    } else if (!strcmp(mode, "invalid_command")) {
        uint32_t cmd = INVALID_COMMAND;
        assert(vrend_decode_ctx_submit_cmd(&decoder.base, &cmd, sizeof(cmd)) == EINVAL);
        assert(compositor.in_error && !vrend_context_lost());
    } else if (!strcmp(mode, "benign_unbind")) {
        assert(!make_current(NULL));
        frame(&a, true);
        assert(created == 2 && !disposed && image_count == 1);
    } else {
        EGLContext old = client.gl_context;
        unsigned name = a.resource.id, old_attachment = attachment;
        if (!strcmp(mode, "dead_context"))
            dead = old;
        else if (!strcmp(mode, "reset_status"))
            reset = old;
        else if (!strcmp(mode, "lost_during_import")) {
            image_failure = EGL_CONTEXT_LOST;
            open_window(&b, 0, 0);
            assert(vrend_context_lost());
        } else if (!strcmp(mode, "gl_lost")) {
            gl_error = GL_CONTEXT_LOST;
        } else if (!strcmp(mode, "wake_pending")) {
            gpu_done = false;
            frame(&a, false);
            inject_loss();
            frame(&a, false);
            assert(!a.resource.egl_image && !released && !destroyed_fence);
            gpu_done = true;
        } else {
            inject_loss();
            if (!strcmp(mode, "bad_context"))
                egl_failure = EGL_BAD_CONTEXT;
            else if (!strcmp(mode, "recreate_retry"))
                create_failure_at = created + 2;
            else if (!strcmp(mode, "bind_retry"))
                bind_failure_at = created + 2;
            else if (!strcmp(mode, "storage_retry"))
                fail_storage = true;
            else
                assert(!strcmp(mode, "egl_lost"));
            if (create_failure_at || bind_failure_at || fail_storage) {
                unsigned before = other_frame;
                assert(submit_frame(&a) == EAGAIN && vrend_context_lost() && !compositor.in_error);
                assert(image_destroyed == 1 && !a.resource.egl_image && !atomic_load(&gb_image_slots));
                assert(!host.gb_candidate && !client.gb_candidate && before == other_frame);
                if (!strcmp(mode, "recreate_retry") || !strcmp(mode, "bind_retry"))
                    assert(client.gl_context == old && !destroyed[*(int *)old]);
            }
        }
        frame(&a, true);
        frame(&a, true);
        assert(!vrend_context_lost() && destroyed[*(int *)old] && client.gl_context != old);
        assert(a.resource.id != name && attachment != old_attachment && image_destroyed == 1);
        assert(released && destroyed_fence && !egl_error);
        if (b.resource.gb_android_image) {
            frame(&b, true);
            close_window(&b);
        }
    }
    close_window(&a);
    assert(!make_current(NULL));
    destroy_context(host.gl_context);
    destroy_context(client.gl_context);
    assert(!vrend_state.gb_resources && !atomic_load(&gb_image_slots) && !gb_image_backing_bytes);
    assert(!atomic_load(&gb_image_diag.pending) && !gb_image_quarantine && fd_count() == start);
    assert(created == disposed && image_count == image_destroyed && dl_count == dl_closed);
    assert(destroyed_fence == released && destroyed_device == destroyed_instance);
    printf("PASS %s\n", mode);
    return 0;
}
