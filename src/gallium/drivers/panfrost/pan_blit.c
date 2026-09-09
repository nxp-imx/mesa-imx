/*
 * Copyright (C) 2014 Broadcom
 * Copyright (C) 2019 Collabora, Ltd.
 * SPDX-License-Identifier: MIT
 */

#include "util/format/u_format.h"
#include "pan_context.h"
#include "pan_resource.h"
#include "pan_trace.h"
#include "pan_util.h"

void
panfrost_blitter_save(struct panfrost_context *ctx,
                      const enum panfrost_blitter_op blitter_op)
{
   struct blitter_context *blitter = ctx->blitter;

   util_blitter_save_vertex_buffers(blitter, ctx->vertex_buffers,
                                    util_last_bit(ctx->vb_mask));
   util_blitter_save_vertex_elements(blitter, ctx->vertex);
   util_blitter_save_vertex_shader(blitter,
                                   ctx->uncompiled[MESA_SHADER_VERTEX]);
   util_blitter_save_rasterizer(blitter, ctx->rasterizer);
   util_blitter_save_viewport(blitter, &ctx->pipe_viewport);
   util_blitter_save_so_targets(blitter, 0, NULL, 0);

   if (blitter_op & PAN_SAVE_FRAGMENT_STATE) {
      if (blitter_op & PAN_SAVE_FRAGMENT_CONSTANT)
         util_blitter_save_fragment_constant_buffer_slot(
            blitter, ctx->constant_buffer[MESA_SHADER_FRAGMENT].cb);

      util_blitter_save_blend(blitter, ctx->blend);
      util_blitter_save_depth_stencil_alpha(blitter, ctx->depth_stencil);
      util_blitter_save_stencil_ref(blitter, &ctx->stencil_ref);
      util_blitter_save_fragment_shader(blitter,
                                        ctx->uncompiled[MESA_SHADER_FRAGMENT]);
      util_blitter_save_sample_mask(blitter, ctx->sample_mask,
                                    ctx->min_samples);
      util_blitter_save_scissor(blitter, &ctx->scissor);
   }

   if (blitter_op & PAN_SAVE_FRAMEBUFFER)
      util_blitter_save_framebuffer(blitter, &ctx->pipe_framebuffer);

   if (blitter_op & PAN_SAVE_TEXTURES) {
      util_blitter_save_fragment_sampler_states(
         blitter, ctx->sampler_count[MESA_SHADER_FRAGMENT],
         (void **)(&ctx->samplers[MESA_SHADER_FRAGMENT]));
      util_blitter_save_fragment_sampler_views(
         blitter, ctx->sampler_view_count[MESA_SHADER_FRAGMENT],
         (struct pipe_sampler_view **)&ctx->sampler_views[MESA_SHADER_FRAGMENT]);
   }

   if (!(blitter_op & PAN_DISABLE_RENDER_COND)) {
      util_blitter_save_render_condition(blitter,
                                         (struct pipe_query *)ctx->cond_query,
                                         ctx->cond_cond, ctx->cond_mode);
   }
}

void
panfrost_blit_no_afbc_legalization(struct pipe_context *pipe,
                                   const struct pipe_blit_info *info)
{
   PAN_TRACE_FUNC(PAN_TRACE_GL_BLIT);

   struct panfrost_context *ctx = pan_context(pipe);

   if (ctx->blitter->exact_blit) {
      panfrost_blitter_save(ctx, PAN_RENDER_BLIT);

      /* Use util_blitter_copy_texture_exact which employs a fragment shader
       * that computes texel coordinates from gl_FragCoord + constant
       * offset. This avoids interpolation precision issues on Mali GPUs
       * for large textures (e.g. 16384 wide).
       */
      util_blitter_copy_texture_exact(ctx->blitter,
                                info->dst.resource, info->dst.level,
                                info->dst.box.x, info->dst.box.y,
                                info->dst.box.z,
                                info->src.resource, info->src.level,
                                &info->src.box);
   } else {
      panfrost_blitter_save(ctx, info->render_condition_enable
                                    ? PAN_RENDER_BLIT_COND
                                    : PAN_RENDER_BLIT);
      util_blitter_blit(ctx->blitter, info, NULL);
   }
}

void
panfrost_blit(struct pipe_context *pipe, const struct pipe_blit_info *info)
{
   PAN_TRACE_FUNC(PAN_TRACE_GL_BLIT);

   struct panfrost_context *ctx = pan_context(pipe);

   if (info->render_condition_enable && !panfrost_render_condition_check(ctx))
      return;

   if (!util_blitter_is_blit_supported(ctx->blitter, info))
      UNREACHABLE("Unsupported blit\n");

   /* Legalize here because it could trigger a recursive blit otherwise */
   struct panfrost_resource *src = pan_resource(info->src.resource);
   enum pipe_format src_view_format = util_format_linear(info->src.format);
   pan_legalize_format(ctx, src, src_view_format, false, false);

   struct panfrost_resource *dst = pan_resource(info->dst.resource);
   enum pipe_format dst_view_format = util_format_linear(info->dst.format);
   pan_legalize_format(ctx, dst, dst_view_format, true, false);

   /* Only flush the batches that actually touch the blit source and
    * destination resources, instead of flushing the entire context. A
    * context-wide flush serializes unrelated work; for mipmap generation
    * (util_gen_mipmap) this runs once per level and the repeated full
    * flushes dominate the frame.
    * Resource-scoped flushes preserve the ordering the blit requires
    * (the source's writer completes before we read it, and the
    * destination's users complete before we overwrite it) without
    * stalling batches that are independent of this blit.
    *
    * The blit only reads the source, so draining the source's writer is
    * enough; flushing every batch that merely reads the source would
    * stall concurrent readers for no benefit. The destination is written,
    * so its readers must be drained as well, which requires the
    * accessing-batches flush.
    *
    * util_gen_mipmap() blits between levels of the same resource, so
    * src == dst is the common case here. Skip the redundant source flush
    * in that case; the destination flush below already covers it. Note
    * that both pan_legalize_format() calls above must still run even when
    * src == dst, because they differ in the write flag and only the
    * write=true call legalizes AFBC-P (SPARSE) for rendering.
    *
    * No explicit flush is needed after the blit: panfrost_batch_update_access()
    * drains the previous writer on any later read or write of the
    * destination, so the next consumer of the blit result is ordered
    * against this batch automatically.
    *
    * These flushes intentionally run after the pan_legalize_format() calls
    * above, even though legalization may replace rsrc->bo via
    * pan_resource_modifier_convert(). That is safe, and must not be reordered:
    *
    *  - The old BO's writer is already drained inside
    *    pan_resource_modifier_convert(), which calls panfrost_flush_writer()
    *    on the resource before migrating the BO. Note that ctx->writers is
    *    keyed by the resource pointer, not by the BO, so that lookup is not
    *    perturbed by the swap.
    *  - Batches that merely read the old BO hold their own reference on it
    *    (panfrost_batch_add_bo_old()), so it stays alive, and reading the
    *    pre-conversion contents is correct for work recorded before this blit.
    *  - The new BO is freshly allocated here, so no other in-flight batch can
    *    reference it.
    *
    * Flushing before legalization would be strictly worse: legalization itself
    * submits the decompressing blit, so any earlier flush would not cover the
    * batches it creates. */
   if (src != dst)
      panfrost_flush_writer(ctx, src, "Blit source");
   panfrost_flush_batches_accessing_rsrc(ctx, dst, "Blit destination");
   panfrost_blit_no_afbc_legalization(pipe, info);
}
