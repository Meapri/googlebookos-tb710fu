/**************************************************************************
 *
 * Copyright (C) 2014 Red Hat Inc.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included
 * in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
 * OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
 * THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR
 * OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
 * ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
 * OTHER DEALINGS IN THE SOFTWARE.
 *
 **************************************************************************/
/* Pinned D93 excerpts for offline builds. File and inclusive line ranges
 * are checked against the full source by run_tests.py --d93. */

/* D93 vrend_winsys_egl.c 459-474 */
   eglDestroyContext(egl->egl_display, egl_ctx);
}

int virgl_egl_make_context_current(struct virgl_egl *egl, virgl_renderer_gl_context virglctx)
{
   EGLContext egl_ctx = (EGLContext)virglctx;

   return eglMakeCurrent(egl->egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                         egl_ctx) ? 0 : -1;
}

virgl_renderer_gl_context virgl_egl_get_current_context(UNUSED struct virgl_egl *egl)
{
   EGLContext egl_ctx = eglGetCurrentContext();
   return (virgl_renderer_gl_context)egl_ctx;
}

/* D93 vrend_winsys_egl.c 649-703 */
   (void)egl; return false;
#endif
}

void *virgl_egl_image_from_android_bridge(struct virgl_egl *egl,
   uint32_t width, uint32_t height, uint32_t format, uint64_t modifier,
   uint32_t planes, int fd, uint32_t stride, uint32_t offset, void **bridge)
{
   *bridge=NULL;
#if defined(__ANDROID__) && defined(__aarch64__) && defined(ENABLE_VULKAN_DLOAD)
   const char *extensions=eglQueryString(egl->egl_display,EGL_EXTENSIONS);
   if (!virgl_egl_has_extension_in_string(extensions,"EGL_ANDROID_image_native_buffer") ||
       !virgl_egl_has_extension_in_string(extensions,"EGL_ANDROID_get_native_client_buffer") ||
       !virgl_has_egl_khr_gl_colorspace(egl)) return NULL;
   struct gb_android_image *g=gb_android_image_create(width,height,format,modifier,planes,fd,stride,offset);
   if (!g) return NULL;
   glFinish();
   if (!gb_android_image_refresh(g)) {gb_android_image_destroy(g);return NULL;}
   PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC native=(PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)eglGetProcAddress("eglGetNativeClientBufferANDROID");
   const EGLint attrs[]={EGL_IMAGE_PRESERVED_KHR,EGL_TRUE,EGL_GL_COLORSPACE_KHR,EGL_GL_COLORSPACE_LINEAR_KHR,EGL_NONE};
   EGLImageKHR image=EGL_NO_IMAGE_KHR;
   if (native) image=eglCreateImageKHR(egl->egl_display,EGL_NO_CONTEXT,EGL_NATIVE_BUFFER_ANDROID,native(g->ahb),attrs);
   if (image==EGL_NO_IMAGE_KHR) {gb_image_log("native_egl_image",eglGetError(),width,height);gb_android_image_destroy(g);return NULL;}
   *bridge=g;return image;
#else
   (void)egl;(void)width;(void)height;(void)format;(void)modifier;(void)planes;(void)fd;(void)stride;(void)offset;return NULL;
#endif
}

bool virgl_egl_android_bridge_refresh(void *bridge)
{
#if defined(__ANDROID__) && defined(__aarch64__) && defined(ENABLE_VULKAN_DLOAD)
   glFinish();return gb_android_image_refresh(bridge);
#else
   (void)bridge;return false;
#endif
}

void virgl_egl_android_bridge_destroy(void *bridge)
{
#if defined(__ANDROID__) && defined(__aarch64__) && defined(ENABLE_VULKAN_DLOAD)
   gb_android_image_destroy(bridge);
#else
   (void)bridge;
#endif
}

void virgl_egl_image_destroy(struct virgl_egl *egl, void *image)
{
   eglDestroyImageKHR(egl->egl_display, image);
}

#ifdef ENABLE_MINIGBM_ALLOCATION
void *virgl_egl_image_from_gbm_bo(struct virgl_egl *egl, struct gbm_bo *bo)
{

/* D93 vrend_renderer.c 824-880 */
/* Independent failure-only cap: ordinary image import successes cannot hide
 * the first compositor resource-read/import failure. Numeric metadata only. */
static atomic_uint gb_android_renderer_diag_reports;
static void gb_android_renderer_failure(const char *event,uint32_t resource_id,
   int result,bool has_sub,bool switched)
{
   unsigned report=atomic_load(&gb_android_renderer_diag_reports);
   do {if (report>=16) return;}
   while (!atomic_compare_exchange_weak(&gb_android_renderer_diag_reports,&report,report+1));
   vrend_printf("GB-ANDROID-IMAGE-RENDERER:{\"schema_version\":1,\"event\":\"%s\",\"resource_id\":%u,\"result\":%d,\"has_sub\":%s,\"context_switch_succeeded\":%s}\n",
      event,resource_id,result,has_sub?"true":"false",switched?"true":"false");
}

static int gb_android_resource_read(struct vrend_context *ctx, struct vrend_resource *res)
{
   if (!res || !res->gb_android_image) return 0;
   bool switched=false;
#ifdef HAVE_EPOXY_EGL_H
   switched=ctx->sub && vrend_hw_switch_context(ctx,true);
   if (switched && virgl_egl_android_bridge_refresh(res->gb_android_image)) return 0;
#endif
   gb_android_renderer_failure("resource_read_failed",res->id,EIO,ctx->sub!=NULL,switched);
   vrend_report_context_error(ctx,VIRGL_ERROR_CTX_ILLEGAL_RESOURCE,res->id);
   return EIO;
}
static bool gb_android_framebuffer_writable(struct vrend_context *ctx)
{
   if (!ctx->sub) return false;
   for (unsigned i=0;i<PIPE_MAX_COLOR_BUFS;i++)
      if (ctx->sub->surf[i] && ctx->sub->surf[i]->texture && ctx->sub->surf[i]->texture->gb_android_image) {
         vrend_report_context_error(ctx,VIRGL_ERROR_CTX_ILLEGAL_RESOURCE,ctx->sub->surf[i]->texture->id);return false;
      }
   if (ctx->sub->zsurf && ctx->sub->zsurf->texture && ctx->sub->zsurf->texture->gb_android_image) return false;
   return true;
}
static int gb_android_shader_reads(struct vrend_context *ctx, bool *active)
{
   if (!ctx->sub) return EINVAL;
   struct vrend_resource *seen[4];unsigned n=0;
   for (unsigned stage=0;stage<PIPE_SHADER_TYPES;stage++) {
      for (unsigned i=0;i<PIPE_MAX_SHADER_IMAGES;i++) {
         struct vrend_resource *res=ctx->sub->image_views[stage][i].texture;
         if (res && res->gb_android_image) {vrend_report_context_error(ctx,VIRGL_ERROR_CTX_ILLEGAL_RESOURCE,res->id);return EROFS;}
      }
      if (ctx->sub->views[stage].num_views>PIPE_MAX_SHADER_SAMPLER_VIEWS) return EINVAL;
      for (unsigned i=0;i<ctx->sub->views[stage].num_views;i++) {
         struct vrend_sampler_view *view=ctx->sub->views[stage].views[i];
         struct vrend_resource *res=view?view->texture:NULL;
         if (!res || !res->gb_android_image) continue;
         bool duplicate=false;for (unsigned j=0;j<n;j++) if (seen[j]==res) duplicate=true;
         if (duplicate) continue;
         if (n==4 || gb_android_resource_read(ctx,res)) return EIO;
         seen[n++]=res;*active=true;
      }
   }
   return 0;
}

/* D93 vrend_renderer.c 7146-7168 */
bool vrend_check_no_error(struct vrend_context *ctx)
{
   GLenum err;

   err = glGetError();
   if (err == GL_NO_ERROR)
      return true;

   while (err != GL_NO_ERROR) {
#ifdef CHECK_GL_ERRORS
      vrend_report_context_error(ctx, VIRGL_ERROR_CTX_UNKNOWN, err);
#else
      vrend_printf("GL error reported (%d) for context %d\n", err, ctx->ctx_id);
#endif
      err = glGetError();
   }

#ifdef CHECK_GL_ERRORS
   return false;
#else
   return true;
#endif
}

/* D93 vrend_renderer.c 10746-10786 */
   atomic_store(&vrend_state.has_waiting_queries,
                !LIST_IS_EMPTY(&vrend_state.waiting_query_list));
}

bool vrend_hw_switch_context(struct vrend_context *ctx, bool now)
{
   if (!ctx)
      return false;

   if (ctx == vrend_state.current_ctx && ctx->ctx_switch_pending == false)
      return true;

   if (ctx->ctx_id != 0 && ctx->in_error) {
      return false;
   }

   ctx->ctx_switch_pending = true;
   if (now == true) {
      vrend_finish_context_switch(ctx);
   }
   vrend_state.current_ctx = ctx;
   return true;
}

static void vrend_finish_context_switch(struct vrend_context *ctx)
{
   if (ctx->ctx_switch_pending == false)
      return;
   ctx->ctx_switch_pending = false;

   if (vrend_state.current_hw_ctx == ctx)
      return;

   vrend_state.current_hw_ctx = ctx;

   vrend_clicbs->make_current(ctx->sub->gl_context);
}

void
vrend_renderer_object_destroy(struct vrend_context *ctx, uint32_t handle)
{

/* D93 vrend_renderer.c 12368-12373 */
   return NULL;
}

int
vrend_renderer_pipe_resource_set_type(struct vrend_context *ctx,
                                      uint32_t res_id,

/* D93 vrend_decode.c 1903-1955 */
static int vrend_decode_ctx_submit_cmd(struct virgl_context *ctx,
                                       const void *buffer,
                                       size_t size)
{
   TRACE_FUNC();
   struct vrend_decode_ctx *gdctx = (struct vrend_decode_ctx *)ctx;
   bool bret;
   int ret;

   bret = vrend_hw_switch_context(gdctx->grctx, true);
   if (bret == false)
      return EINVAL;

   const uint32_t *typed_buf = (const uint32_t *)buffer;
   const uint32_t buf_total = (uint32_t)(size / sizeof(uint32_t));
   uint32_t buf_offset = 0;

   while (buf_offset < buf_total) {
      const uint32_t cur_offset = buf_offset;
      const uint32_t *buf = &typed_buf[buf_offset];
      uint32_t len = *buf >> 16;
      uint32_t cmd = *buf & 0xff;

      if (cmd >= VIRGL_MAX_COMMANDS)
         return EINVAL;

      buf_offset += len + 1;

      ret = 0;
      /* check if the guest is doing something bad */
      if (buf_offset > buf_total) {
         vrend_report_buffer_error(gdctx->grctx, 0);
         break;
      }

      VREND_DEBUG(dbg_cmd, gdctx->grctx, "%-4d %-20s len:%d\n",
                  cur_offset, vrend_get_comand_name(cmd), len);

      TRACE_SCOPE_SLOW(vrend_get_comand_name(cmd));

      ret = decode_table[cmd](gdctx->grctx, buf, len);
      if (!vrend_check_no_error(gdctx->grctx) && !ret)
         ret = EINVAL;
      if (ret) {
         vrend_printf("context %d failed to dispatch %s: %d\n",
               gdctx->base.ctx_id, vrend_get_comand_name(cmd), ret);
         if (ret == EINVAL)
            vrend_report_buffer_error(gdctx->grctx, *buf);
         return ret;
      }
   }
   return 0;
}
