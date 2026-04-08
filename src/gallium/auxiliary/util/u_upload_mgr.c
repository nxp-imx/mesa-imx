/**************************************************************************
 *
 * Copyright 2009 VMware, Inc.
 * All Rights Reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the
 * "Software"), to deal in the Software without restriction, including
 * without limitation the rights to use, copy, modify, merge, publish,
 * distribute, sub license, and/or sell copies of the Software, and to
 * permit persons to whom the Software is furnished to do so, subject to
 * the following conditions:
 *
 * The above copyright notice and this permission notice (including the
 * next paragraph) shall be included in all copies or substantial portions
 * of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
 * OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
 * MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NON-INFRINGEMENT.
 * IN NO EVENT SHALL VMWARE AND/OR ITS SUPPLIERS BE LIABLE FOR
 * ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
 * TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
 * SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 *
 **************************************************************************/

/* Helper utility for uploading user buffers & other data, and
 * coalescing small buffers into larger ones.
 */

#include "pipe/p_defines.h"
#include "util/u_inlines.h"
#include "pipe/p_context.h"
#include "util/u_memory.h"
#include "util/u_math.h"
#include "util/list.h"

#include "u_upload_mgr.h"

struct u_upload_buffer_node {
   struct list_head link;
   bool  bfence; /* Ready to create fence */
   struct pipe_fence_handle *fence; /* Upload fence */
   struct pipe_resource *buffer;   /* Upload buffer. */
   struct pipe_transfer *transfer; /* Transfer object for the upload buffer. */
   uint8_t *map;    /* Pointer to the mapped upload buffer. */
   unsigned buffer_size; /* Same as buffer->width0. */
   unsigned offset; /* Aligned offset to the upload buffer, pointing
                     * at the first unused byte. */
};

struct u_upload_mgr {
   struct pipe_context *pipe;

   unsigned default_size;  /* Minimum size of the upload buffer, in bytes. */
   unsigned bind;          /* Bitmask of PIPE_BIND_* flags. */
   enum pipe_resource_usage usage;
   unsigned flags;
   unsigned map_flags;     /* Bitmask of PIPE_MAP_* flags. */
   bool map_persistent; /* If persistent mappings are supported. */

   struct u_upload_buffer_node *node;
   struct list_head node_list;/* Free list for buffer reuse */
   unsigned max_buffers;
   unsigned n_buffers;
};


struct u_upload_mgr *
u_upload_create(struct pipe_context *pipe, unsigned default_size,
                unsigned bind, enum pipe_resource_usage usage, unsigned flags)
{
   struct u_upload_mgr *upload = CALLOC_STRUCT(u_upload_mgr);
   if (!upload)
      return NULL;

   upload->pipe = pipe;
   upload->default_size = default_size;
   upload->bind = bind;
   upload->usage = usage;
   upload->flags = flags;
   upload->n_buffers = 0;
   upload->max_buffers = 3; /* Limited to 3 buffers */
   upload->node = NULL;

   list_inithead(&upload->node_list);

   upload->map_persistent =
      pipe->screen->caps.buffer_map_persistent_coherent;

   if (upload->map_persistent) {
      upload->map_flags = PIPE_MAP_WRITE |
                          PIPE_MAP_UNSYNCHRONIZED |
                          PIPE_MAP_PERSISTENT |
                          PIPE_MAP_COHERENT;
   }
   else {
      upload->map_flags = PIPE_MAP_WRITE |
                          PIPE_MAP_UNSYNCHRONIZED |
                          PIPE_MAP_FLUSH_EXPLICIT;
   }

   return upload;
}

struct u_upload_mgr *
u_upload_create_default(struct pipe_context *pipe)
{
   return u_upload_create(pipe, 4 * 1024 * 1024,
                          PIPE_BIND_VERTEX_BUFFER |
                          PIPE_BIND_INDEX_BUFFER |
                          PIPE_BIND_CONSTANT_BUFFER,
                          PIPE_USAGE_STREAM, 0);
}

struct u_upload_mgr *
u_upload_clone(struct pipe_context *pipe, struct u_upload_mgr *upload)
{
   struct u_upload_mgr *result = u_upload_create(pipe, upload->default_size,
                                                 upload->bind, upload->usage,
                                                 upload->flags);
   if (!upload->map_persistent && result->map_persistent)
      u_upload_disable_persistent(result);

   return result;
}

void
u_upload_disable_persistent(struct u_upload_mgr *upload)
{
   upload->map_persistent = false;
   upload->map_flags &= ~(PIPE_MAP_COHERENT | PIPE_MAP_PERSISTENT);
   upload->map_flags |= PIPE_MAP_FLUSH_EXPLICIT;
}

static void
upload_unmap_internal(struct u_upload_mgr *upload, struct u_upload_buffer_node* node,  bool destroying)
{
   if ((!destroying && upload->map_persistent) || !node || !node->transfer)
      return;

   struct pipe_box *box = &node->transfer->box;

   if (!upload->map_persistent && (int) node->offset > box->x) {
      pipe_buffer_flush_mapped_range(upload->pipe, node->transfer,
                                     box->x, node->offset - box->x);
   }

   pipe_buffer_unmap(upload->pipe, node->transfer);
   node->transfer = NULL;
   node->map = NULL;
}


void
u_upload_unmap(struct u_upload_mgr *upload)
{
   upload_unmap_internal(upload, upload->node, false);
}

static void
u_upload_free_node(struct u_upload_mgr *upload, struct u_upload_buffer_node* node, bool releasebuf)
{
   struct pipe_screen *screen = upload->pipe->screen;

   upload_unmap_internal(upload, node, true);

   /* Release fence reference if present */
   if (node->fence) {
      screen->fence_reference(screen, &node->fence, NULL);
   }

   if (releasebuf) {
      /* Release the buffer */
      pipe_resource_release(upload->pipe, node->buffer);
   }

   FREE(node);
}

static struct u_upload_buffer_node*
u_upload_alloc_node(struct u_upload_mgr *upload, struct pipe_resource **releasebuf)
{
   struct u_upload_buffer_node *node = CALLOC_STRUCT(u_upload_buffer_node);
   if (!node) return NULL;

   memset(node, 0, sizeof *node);

   list_addtail(&node->link, &upload->node_list);
   upload->n_buffers++;

   /* Remove and actually release oldest buffers if we exceed the limit */
   if (upload->n_buffers > upload->max_buffers) {
      struct u_upload_buffer_node *oldest =
         list_first_entry(&upload->node_list, struct u_upload_buffer_node, link);
      list_del(&oldest->link);
      *releasebuf = oldest->buffer;
      u_upload_free_node(upload, oldest, false);
      upload->n_buffers--;
   }
   return node;
}

void
u_upload_destroy(struct u_upload_mgr *upload)
{
   /* Free all buffers in the node list */
   list_for_each_entry_safe(struct u_upload_buffer_node, node, &upload->node_list, link) {
      list_del(&node->link);
      u_upload_free_node(upload, node, true);
   }

   FREE(upload);
}

/* Return the allocated buffer size or 0 if it failed. */
static unsigned
u_upload_alloc_buffer(struct u_upload_mgr *upload, unsigned min_size, struct pipe_resource **releasebuf)
{
   struct pipe_screen *screen = upload->pipe->screen;
   struct pipe_resource buffer;
   unsigned size;

   *releasebuf = NULL;

   if (upload->node)
      upload->node->bfence = true;

   /* Calculate required size */
   size = align(MAX2(upload->default_size, min_size), 4096);

   /* Check node list for a suitable buffer */
   list_for_each_entry_safe(struct u_upload_buffer_node, node, &upload->node_list, link) {
      if (node->buffer_size < size)
         continue;

      /* If it is not complete, try next buffer */
      if (node->bfence || !node->fence)
         continue;

      /* Check if the fence has been signaled (GPU is done with buffer) */
      bool fence_signaled = screen->fence_finish(screen, NULL, node->fence, 0);

      /* If fence is not signaled, try next buffer */
      if (!fence_signaled)
         continue;

      /* Release the fence */
      screen->fence_reference(screen, &node->fence, NULL);
      node->fence = NULL;

      /* Buffer is already mapped, just reset offset */
      node->offset = 0;

      /* Reuse this buffer from node list */
      upload->node = node;
      return upload->node->buffer_size;
   }

   /* Allocate a new one:
    */
   memset(&buffer, 0, sizeof buffer);
   buffer.target = PIPE_BUFFER;
   buffer.format = PIPE_FORMAT_R8_UNORM; /* want TYPELESS or similar */
   buffer.bind = upload->bind;
   buffer.usage = upload->usage;
   buffer.flags = upload->flags | PIPE_RESOURCE_FLAG_SINGLE_THREAD_USE;
   buffer.width0 = size;
   buffer.height0 = 1;
   buffer.depth0 = 1;
   buffer.array_size = 1;

   if (upload->map_persistent) {
      buffer.flags |= PIPE_RESOURCE_FLAG_MAP_PERSISTENT |
                      PIPE_RESOURCE_FLAG_MAP_COHERENT;
   }

   struct u_upload_buffer_node* node = u_upload_alloc_node(upload, releasebuf);
   if (!node)
      return 0;

   node->buffer = screen->resource_create(screen, &buffer);
   if (node->buffer == NULL)
      return 0;

   /* Map the new buffer. */
   node->map = pipe_buffer_map_range(upload->pipe, node->buffer,
                                       0, size, upload->map_flags,
                                       &node->transfer);
   if (node->map == NULL) {
      pipe_resource_release(upload->pipe, node->buffer);
      node->buffer = NULL;
      return 0;
   }

   /* Set buffer node */
   upload->node = node;
   node->buffer_size = size;
   node->offset = 0;
   return size;
}

#if MESA_DEBUG
DEBUG_GET_ONCE_BOOL_OPTION(force_reallocate, "U_UPLOAD_FORCE_REALLOCATE", false)
#endif

static inline bool
force_reallocate(void)
{
#if MESA_DEBUG
   return debug_get_option_force_reallocate();
#else
   return false;
#endif
}

void
u_upload_alloc(struct u_upload_mgr *upload,
               unsigned min_out_offset,
               unsigned size,
               unsigned alignment,
               unsigned *out_offset,
               struct pipe_resource **outbuf,
               struct pipe_resource **releasebuf,
               void **ptr)
{
   unsigned buffer_size = upload->node ? upload->node->buffer_size : 0;
   unsigned offset = MAX2(min_out_offset, upload->node ? upload->node->offset : 0);

   offset = align(offset, alignment);

   /* Make sure we have enough space in the upload buffer
    * for the sub-allocation.
    */
   if (force_reallocate() || unlikely(offset + size > buffer_size)) {
      /* Allocate a new buffer and set the offset to the smallest one. */
      offset = align(min_out_offset, alignment);
      buffer_size = u_upload_alloc_buffer(upload, offset + size, releasebuf);

      if (unlikely(!buffer_size)) {
         *out_offset = ~0;
         *ptr = NULL;
         *releasebuf = NULL;
         return;
      }
   } else {
      *releasebuf = NULL;
   }

   if (unlikely(!upload->node->map)) {
      upload->node->map = pipe_buffer_map_range(upload->pipe, upload->node->buffer,
                                          offset,
                                          buffer_size - offset,
                                          upload->map_flags,
                                          &upload->node->transfer);
      if (unlikely(!upload->node->map)) {
         upload->node->transfer = NULL;
         *out_offset = ~0;
         *ptr = NULL;
         *releasebuf = NULL;
         return;
      }

      upload->node->map -= offset;
   }

   assert(offset < buffer_size);
   assert(offset + size <= buffer_size);
   assert(size);

   /* Emit the return values: */
   *ptr = upload->node->map + offset;
   *out_offset = offset;
   *outbuf = upload->node->buffer;

   upload->node->offset = offset + size;
}

void
u_upload_alloc_ref(struct u_upload_mgr *upload,
               unsigned min_out_offset,
               unsigned size,
               unsigned alignment,
               unsigned *out_offset,
               struct pipe_resource **outbuf,
               void **ptr)
{
   struct pipe_resource *pres = NULL;
   struct pipe_resource *releasebuf = NULL;

   u_upload_alloc(upload, min_out_offset, size, alignment, out_offset, &pres, &releasebuf, ptr);
   pipe_resource_release(upload->pipe, releasebuf);
   pipe_resource_reference(outbuf, pres);
}

void
u_upload_data(struct u_upload_mgr *upload,
              unsigned min_out_offset,
              unsigned size,
              unsigned alignment,
              const void *data,
              unsigned *out_offset,
              struct pipe_resource **outbuf,
              struct pipe_resource **releasebuf)
{
   uint8_t *ptr;

   u_upload_alloc(upload, min_out_offset, size, alignment,
                  out_offset, outbuf, releasebuf,
                  (void**)&ptr);
   if (ptr)
      memcpy(ptr, data, size);
}

void
u_upload_data_ref(struct u_upload_mgr *upload,
              unsigned min_out_offset,
              unsigned size,
              unsigned alignment,
              const void *data,
              unsigned *out_offset,
              struct pipe_resource **outbuf)
{
   struct pipe_resource *pres = NULL;
   struct pipe_resource *releasebuf = NULL;

   u_upload_data(upload, min_out_offset, size, alignment, data, out_offset, &pres, &releasebuf);
   pipe_resource_release(upload->pipe, releasebuf);
   pipe_resource_reference(outbuf, pres);
}

void
u_upload_submit(struct u_upload_mgr *upload)
{
   struct pipe_screen *screen = upload->pipe->screen;

   list_for_each_entry_safe(struct u_upload_buffer_node, node, &upload->node_list, link) {
      /* Create fence for the available buffer */
      if (!node->bfence) continue;
      upload->pipe->flush(upload->pipe, &node->fence, PIPE_FLUSH_ASYNC);
      node->bfence = false;
   }
}
