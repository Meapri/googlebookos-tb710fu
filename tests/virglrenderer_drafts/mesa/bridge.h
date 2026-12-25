/* SPDX-License-Identifier: Apache-2.0
 * llvmpipe supplies GLES and real EGLImages. Only the Vulkan/AHB dispatch,
 * native-buffer conversion and explicitly injected failures are fakes.
 */
#define vkr_library_load e2e_vkr_library_load
#define vkr_library_unload e2e_vkr_library_unload
#include "mock_gpu.h"
#undef vkr_library_load
#undef vkr_library_unload

static EGLContext old_ctx, dead_ctx, reset_ctx;
static bool fail_bind, fail_image;
static unsigned fail_create, frees_before, images_before, image_count, image_drops;
static EGLint fake_error;
void e2e_gpu(int done)
{
    successful_imports = true;
    gpu_done = done;
    gpu_lost = false;
}
void e2e_lost(void) { gpu_lost = true; }
unsigned e2e_slots(void) { return atomic_load(&gb_image_slots); }
void e2e_fault(const char *name)
{
    dead_ctx = reset_ctx = NULL;
    old_ctx = epoxy_eglGetCurrentContext();
    assert(old_ctx && gb_image_backing_bytes && e2e_slots());
    frees_before = destroyed_fence;
    images_before = image_count;
    if (!strcmp(name, "dead_context"))
        dead_ctx = old_ctx;
    else if (!strcmp(name, "reset_status"))
        reset_ctx = old_ctx;
    else if (!strcmp(name, "subcontext_bind"))
        fail_bind = true; /* next CREATE_SUB_CTX, after the cached submit probe */
    else if (!strcmp(name, "lost_during_import"))
        fail_image = true;
    else {
        /* Force a rebind even if the renderer caches the current context. */
        assert(epoxy_eglMakeCurrent(epoxy_eglGetCurrentDisplay(), EGL_NO_SURFACE, EGL_NO_SURFACE,
                                    EGL_NO_CONTEXT));
        fail_bind = true;
        if (!strcmp(name, "recreate_retry"))
            fail_create = 2;
    }
}
void e2e_recovered(void)
{
    assert(epoxy_eglGetCurrentContext() && epoxy_eglGetCurrentContext() != old_ctx);
    assert(!fail_bind && !fail_image && !fail_create && !fake_error);
    assert(destroyed_fence > frees_before && image_count > images_before && image_drops > 0);
}
void e2e_clean(void)
{
    assert(!atomic_load(&gb_image_diag.pending) && !atomic_load(&gb_image_diag.active));
    assert(!gb_image_quarantine && !gb_image_backing_bytes && !e2e_slots());
    assert(dl_count == dl_closed && destroyed_instance == destroyed_device);
    assert(image_drops == image_count && destroyed_fence == released);
}
static EGLBoolean test_make_current(EGLDisplay d, EGLSurface draw, EGLSurface read, EGLContext ctx)
{
    if (ctx && fail_bind) {
        fail_bind = false;
        /* Some drivers leave the old context current. Exercise the harder
         * case where even GL dispatch is unavailable after a failed bind. */
        assert(epoxy_eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT));
        fake_error = EGL_CONTEXT_LOST;
        return EGL_FALSE;
    }
    return epoxy_eglMakeCurrent(d, draw, read, ctx);
}
static EGLContext test_create(EGLDisplay d, EGLConfig cfg, EGLContext share, const EGLint *attrs)
{
    if (fail_create && --fail_create == 0)
        return EGL_NO_CONTEXT;
    return epoxy_eglCreateContext(d, cfg, share, attrs);
}
static EGLint test_error(void)
{
    EGLint error = fake_error;
    fake_error = 0;
    return error ? error : epoxy_eglGetError();
}
static const GLubyte *test_string(GLenum name)
{
    if (name == GL_VERSION && dead_ctx && epoxy_eglGetCurrentContext() == dead_ctx)
        return NULL;
    return epoxy_glGetString(name);
}
static GLenum test_reset(void)
{
    return reset_ctx && epoxy_eglGetCurrentContext() == reset_ctx ? GL_GUILTY_CONTEXT_RESET
                                                                  : GL_NO_ERROR;
}
static EGLClientBuffer e2e_native(const struct AHardwareBuffer *b) { return (EGLClientBuffer)b; }
static EGLImageKHR test_image(EGLDisplay d, EGLContext c, EGLenum t, EGLClientBuffer b,
                              const EGLint *a)
{
    if (t != EGL_NATIVE_BUFFER_ANDROID)
        return epoxy_eglCreateImageKHR(d, c, t, b, a);
    assert(b);
    if (fail_image) {
        fail_image = false;
        fake_error = EGL_CONTEXT_LOST;
        return EGL_NO_IMAGE_KHR;
    }
    uint32_t px[32 * 32];
    for (unsigned i = 0; i < 32 * 32; i++)
        px[i] = 0xff00ff00u;
    GLint prev = 0;
    GLuint tex;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev);
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 32, 32, 0, GL_RGBA, GL_UNSIGNED_BYTE, px);
    glFinish();
    glBindTexture(GL_TEXTURE_2D, prev);
    const EGLint attrs[] = {EGL_GL_TEXTURE_LEVEL_KHR, 0, EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
    EGLImageKHR image = epoxy_eglCreateImageKHR(d, eglGetCurrentContext(), EGL_GL_TEXTURE_2D_KHR,
                                                (EGLClientBuffer)(uintptr_t)tex, attrs);
    assert(image != EGL_NO_IMAGE_KHR);
    glDeleteTextures(1, &tex);
    image_count++;
    return image;
}
static EGLBoolean test_drop(EGLDisplay d, EGLImageKHR image)
{
    PFNEGLDESTROYIMAGEKHRPROC drop =
        (PFNEGLDESTROYIMAGEKHRPROC)epoxy_eglGetProcAddress("eglDestroyImageKHR");
    assert(drop);
    EGLBoolean ok = drop(d, image);
    assert(ok);
    image_drops++;
    return ok;
}
static void *test_proc(const char *name)
{
    if (!strcmp(name, "eglDestroyImageKHR"))
        return (void *)test_drop;
    if (!strcmp(name, "eglGetNativeClientBufferANDROID"))
        return (void *)e2e_native;
    if (!strcmp(name, "glGetGraphicsResetStatusKHR"))
        return (void *)test_reset;
    return (void *)epoxy_eglGetProcAddress(name);
}
#undef eglCreateImageKHR
#undef eglDestroyImageKHR
#undef eglGetProcAddress
#undef eglGetError
#undef eglMakeCurrent
#undef eglCreateContext
#undef glGetString
#define eglCreateImageKHR test_image
#define eglDestroyImageKHR test_drop
#define eglGetProcAddress test_proc
#define eglGetError test_error
#define eglMakeCurrent test_make_current
#define eglCreateContext test_create
#define glGetString test_string
