/*
 * Copyright © 2014 Broadcom
 * Copyright © 208 Alyssa Rosenzweig
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice (including the next
 * paragraph) shall be included in all copies or substantial portions of the
 * Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
 * THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */

#include <errno.h>
#include <linux/dma-heap.h>
#include <sys/ioctl.h>
#include <fcntl.h>
#include <unistd.h>

#include "util/format/u_format.h"
#include "util/os_file.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "util/u_screen.h"

#include "drm-uapi/drm.h"
#include "panfrost/pan_public.h"
#include "renderonly/renderonly.h"
#include "panfrost_drm_public.h"
#include "xf86drm.h"

struct renderonly_scanout *
panfrost_create_kms_dumb_buffer_for_resource(struct pipe_resource *rsc,
                                             struct renderonly *ro,
                                             struct winsys_handle *out_handle)
{
   /* Find the smallest width alignment that gives us a 64byte aligned stride */
   unsigned blk_sz = util_format_get_blocksize(rsc->format);
   struct renderonly_scanout *scanout = NULL;
   int dma_heap_fd = -1;
   int dmabuf_fd = -1;
   uint32_t gem_handle = 0;
   struct drm_gem_close gem_close = {0};

   assert(blk_sz);

   unsigned align_w = 1;
   for (unsigned i = 1; i <= blk_sz; i++) {
      if (!((64 * i) % blk_sz)) {
         align_w = (64 * i) / blk_sz;
         break;
      }
   }

   /* Calculate buffer dimensions and size */
   unsigned width = ALIGN_NPOT(rsc->width0, align_w);
   unsigned height = rsc->height0;
   unsigned bpp = util_format_get_blocksizebits(rsc->format);
   unsigned stride = (width * bpp) / 8;
   size_t size = stride * height;

   /* Open CMA DMA heap for scanout buffer */
   dma_heap_fd = open("/dev/dma_heap/linux,cma-uncached", O_RDONLY | O_CLOEXEC);
   if (dma_heap_fd < 0) {
      fprintf(stderr, "Failed to open DMA heap: %s\n", strerror(errno));
      return NULL;
   }

   /* Allocate from DMA heap */
   struct dma_heap_allocation_data heap_data = {
      .len = size,
      .fd_flags = O_RDWR | O_CLOEXEC,
      .heap_flags = 0,
   };

   int err = ioctl(dma_heap_fd, DMA_HEAP_IOCTL_ALLOC, &heap_data);
   close(dma_heap_fd);

   if (err < 0) {
      fprintf(stderr, "DMA_HEAP_IOCTL_ALLOC failed: %s\n", strerror(errno));
      return NULL;
   }

   dmabuf_fd = heap_data.fd;

   /* Verify stride alignment */
   if (stride % 64)
      goto free_buffer;

   /* Import dmabuf as GEM handle */
   err = drmPrimeFDToHandle(ro->kms_fd, dmabuf_fd, &gem_handle);
   if (err < 0) {
      fprintf(stderr, "drmPrimeFDToHandle failed: %s\n", strerror(errno));
      goto free_buffer;
   }

   simple_mtx_lock(&ro->bo_map_lock);
   scanout = util_sparse_array_get(&ro->bo_map, gem_handle);
   simple_mtx_unlock(&ro->bo_map_lock);

   if (!scanout)
      goto free_buffer;

   scanout->handle = gem_handle;
   scanout->stride = stride;
   assert(p_atomic_read(&scanout->refcnt) == 0);
   p_atomic_set(&scanout->refcnt, 1);

   if (!out_handle) {
      /* Caller doesn't need the fd, close it */
      close(dmabuf_fd);
      return scanout;
   }

   /* fill in winsys handle */
   memset(out_handle, 0, sizeof(*out_handle));
   out_handle->type = WINSYS_HANDLE_TYPE_FD;
   out_handle->stride = stride;
   out_handle->handle = dmabuf_fd; /* Transfer ownership of fd to caller */

   return scanout;

free_buffer:
   /* If an error occurred, make sure we reset the scanout object before
    * leaving.
    */
   if (scanout)
      memset(scanout, 0, sizeof(*scanout));

   if (gem_handle) {
      gem_close.handle = gem_handle;
      drmIoctl(ro->kms_fd, DRM_IOCTL_GEM_CLOSE, &gem_close);
   }

   close(dmabuf_fd);

   return NULL;
}

struct pipe_screen *
panfrost_drm_screen_create(int fd, const struct pipe_screen_config *config)
{
   return u_pipe_screen_lookup_or_create(os_dupfd_cloexec(fd), config, NULL,
                                         panfrost_create_screen);
}

struct pipe_screen *
panfrost_drm_screen_create_renderonly(int fd, struct renderonly *ro,
                                      const struct pipe_screen_config *config)
{
   return u_pipe_screen_lookup_or_create(os_dupfd_cloexec(fd), config, ro,
                                         panfrost_create_screen);
}
