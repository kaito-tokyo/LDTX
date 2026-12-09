// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include "LDTXWebWidgetWire.h"

#include <math.h>
#include <string.h>

static void multiply(const float p[6], const float q[6], float out[6]) {
  float o[6] = {
      p[0] * q[0] + p[2] * q[1], p[1] * q[0] + p[3] * q[1],        p[0] * q[2] + p[2] * q[3],
      p[1] * q[2] + p[3] * q[3], p[0] * q[4] + p[2] * q[5] + p[4], p[1] * q[4] + p[3] * q[5] + p[5],
  };
  memcpy(out, o, sizeof o);
}

/// The bounding box of rectangle (x, y, w, h) under transform m, as (x, y, w, h).
static void bounds(const float m[6], float x, float y, float w, float h, float out[4]) {
  float xs[4] = {x, x + w, x, x + w}, ys[4] = {y, y, y + h, y + h};
  float minX = INFINITY, minY = INFINITY, maxX = -INFINITY, maxY = -INFINITY;
  for (int k = 0; k < 4; k++) {
    float px = m[0] * xs[k] + m[2] * ys[k] + m[4];
    float py = m[1] * xs[k] + m[3] * ys[k] + m[5];
    minX = fminf(minX, px);
    minY = fminf(minY, py);
    maxX = fmaxf(maxX, px);
    maxY = fmaxf(maxY, py);
  }
  out[0] = minX;
  out[1] = minY;
  out[2] = maxX - minX;
  out[3] = maxY - minY;
}

/// One clip in canvas pixels: its edges (left, top, right, bottom) and its corner radii in the
/// order of LDTXWebWidgetRadii.
typedef struct {
  float edges[4];
  float radii[8];
} Cut;

/// The cut of rectangle (x, y, w, h) with corner radii `radii` (NULL for square) under transform
/// m: its bounding box, rounded only when m neither rotates nor skews.
static Cut cut(const float m[6], float x, float y, float w, float h, const float *radii) {
  Cut c;
  float box[4];
  bounds(m, x, y, w, h, box);
  c.edges[0] = box[0];
  c.edges[1] = box[1];
  c.edges[2] = box[0] + box[2];
  c.edges[3] = box[1] + box[3];
  memset(c.radii, 0, sizeof c.radii);
  if (radii && m[1] == 0 && m[2] == 0) {
    // A flip moves each corner to the other side; corners are numbered clockwise from the top left.
    static const int flips[4][4] = {{0, 1, 2, 3}, {1, 0, 3, 2}, {3, 2, 1, 0}, {2, 3, 0, 1}};
    const int *to = flips[(m[0] < 0) | (m[3] < 0) << 1];
    for (int k = 0; k < 4; k++) {
      c.radii[2 * to[k]] = radii[2 * k] * fabsf(m[0]);
      c.radii[2 * to[k] + 1] = radii[2 * k + 1] * fabsf(m[3]);
    }
  }
  return c;
}

/// Clips `item` to the intersection of `cuts`, rounding each corner of it as the cuts that have
/// that corner there round theirs.
static void clip_to(LDTXWebWidgetItem *item, const Cut *cuts, size_t count) {
  float e[4] = {-INFINITY, -INFINITY, INFINITY, INFINITY};
  for (size_t i = 0; i < count; i++) {
    e[0] = fmaxf(e[0], cuts[i].edges[0]);
    e[1] = fmaxf(e[1], cuts[i].edges[1]);
    e[2] = fminf(e[2], cuts[i].edges[2]);
    e[3] = fminf(e[3], cuts[i].edges[3]);
  }
  memset(item->clipRadii, 0, sizeof item->clipRadii);
  // The edges that meet at each corner, clockwise from the top left.
  static const int corners[4][2] = {{0, 1}, {2, 1}, {2, 3}, {0, 3}};
  for (size_t i = 0; i < count; i++) {
    for (int k = 0; k < 4; k++) {
      int h = corners[k][0], v = corners[k][1];
      if (cuts[i].edges[h] != e[h] || cuts[i].edges[v] != e[v])
        continue;
      item->clipRadii[2 * k] = fmaxf(item->clipRadii[2 * k], cuts[i].radii[2 * k]);
      item->clipRadii[2 * k + 1] = fmaxf(item->clipRadii[2 * k + 1], cuts[i].radii[2 * k + 1]);
    }
  }
  item->clip[0] = e[0];
  item->clip[1] = e[1];
  item->clip[2] = fmaxf(0, e[2] - e[0]);
  item->clip[3] = fmaxf(0, e[3] - e[1]);
  item->hasClip = 1;
}

#define RECORDS(t, name) ((const LDTXWebWidget##name *)(t)->tables[LDTXWebWidgetTable##name].records)

/// The 2D transform of reference `ref`, or 0 for a projective one, which is not drawn yet.
static int transform(const LDTXWebWidgetTables *t, uint32_t ref, float m[6]) {
  uint32_t index = ref & LDTX_WEB_WIDGET_TRANSFORM_INDEX_MASK;
  switch (ref >> LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT) {
  case LDTXWebWidgetTransformTranslate: {
    const LDTXWebWidgetTranslate *r = &RECORDS(t, Translate)[index];
    const float translate[6] = {1, 0, 0, 1, r->tx, r->ty};
    memcpy(m, translate, sizeof translate);
    return 1;
  }
  case LDTXWebWidgetTransformAffine:
    memcpy(m, &RECORDS(t, Affine)[index], 6 * sizeof(float));
    return 1;
  default:
    return 0;
  }
}

/// Places `item` as `place` says: its transform, box, opacity and its clip chain. Returns 0 if it
/// is not drawn.
static int placed(const LDTXWebWidgetTables *t, const LDTXWebWidgetPlace *place, LDTXWebWidgetItem *item) {
  const LDTXWebWidgetPlacement *placement = &RECORDS(t, Placement)[place->placement];
  if (!transform(t, placement->transform, item->m))
    return 0;
  item->x = place->x;
  item->y = place->y;
  item->w = place->w;
  item->h = place->h;
  item->opacity = placement->opacity;
  item->source = LDTX_WEB_WIDGET_NO_STRING;
  item->fontFamily = LDTX_WEB_WIDGET_NO_STRING;
  // Validation bounds a clip chain's depth, so the walk ends.
  Cut cuts[LDTX_WEB_WIDGET_MAXIMUM_CLIP_DEPTH];
  size_t count = 0;
  for (uint32_t index = placement->clip; index != 0 && count < LDTX_WEB_WIDGET_MAXIMUM_CLIP_DEPTH;) {
    const LDTXWebWidgetClip *clip = &RECORDS(t, Clip)[index];
    float m[6];
    if (!transform(t, clip->transform, m))
      return 0;
    cuts[count++] = cut(m, clip->x, clip->y, clip->w, clip->h, clip->radii ? RECORDS(t, Radii)[clip->radii].r : NULL);
    index = clip->parent;
  }
  if (count)
    clip_to(item, cuts, count);
  return 1;
}

static void radii(const LDTXWebWidgetTables *t, uint32_t index, LDTXWebWidgetItem *item) {
  memcpy(item->radii, RECORDS(t, Radii)[index].r, sizeof item->radii);
}

/// Resolves content record `index` of the table of `tag` into an item of kind paint that names it.
static int paint(const LDTXWebWidgetTables *t, uint8_t tag, uint32_t index, LDTXWebWidgetItem *item) {
  // Every content record begins with its place.
  const uint8_t *records = t->tables[ldtx_web_widget_tables_table(tag)].records;
  item->kind = LDTXWebWidgetItemKindPaint;
  item->tag = tag;
  if (!placed(t, (const LDTXWebWidgetPlace *)(records + (size_t)index * ldtx_web_widget_tables_record_size(tag)), item))
    return 0;
  item->source = index;
  return 1;
}

/// Resolves content record `index` of the table of `tag` into `item`. Returns 0 if it is not drawn.
static int resolve(const LDTXWebWidgetTables *t, uint8_t tag, uint32_t index, LDTXWebWidgetItem *item) {
  memset(item, 0, sizeof *item);
  switch (tag) {
  case LDTXWebWidgetTagFill: {
    const LDTXWebWidgetFill *r = &RECORDS(t, Fill)[index];
    item->kind = LDTXWebWidgetItemKindBox;
    item->fill = r->color;
    radii(t, r->radii, item);
    return placed(t, &r->place, item);
  }
  case LDTXWebWidgetTagBorder: {
    const LDTXWebWidgetBorder *r = &RECORDS(t, Border)[index];
    item->kind = LDTXWebWidgetItemKindBox;
    item->fill = r->background;
    item->border = r->color;
    item->borderWidth = r->width;
    radii(t, r->radii, item);
    return placed(t, &r->place, item);
  }
  case LDTXWebWidgetTagImage: {
    const LDTXWebWidgetImage *r = &RECORDS(t, Image)[index];
    item->kind = LDTXWebWidgetItemKindImage;
    radii(t, r->radii, item);
    if (!placed(t, &r->place, item))
      return 0;
    item->source = r->source;
    return 1;
  }
  case LDTXWebWidgetTagTextLine: {
    const LDTXWebWidgetTextLine *r = &RECORDS(t, TextLine)[index];
    // A stroked line is painted from its glyphs' outlines.
    if (r->strokeOrBlur > 0)
      return paint(t, tag, index, item);
    const LDTXWebWidgetFont *font = &RECORDS(t, Font)[r->font];
    item->kind = LDTXWebWidgetItemKindText;
    item->fill = r->color;
    item->fontSize = font->size;
    item->fontWeight = font->weight;
    item->italic = font->style & LDTXWebWidgetFontItalic;
    item->letterSpacing = r->letterSpacing;
    item->wordSpacing = r->wordSpacing;
    item->glyphStart = r->glyphFirst;
    item->glyphCount = r->glyphCount;
    item->typeset = r->mode & LDTXWebWidgetTextTypeset;
    if (!placed(t, &r->place, item))
      return 0;
    item->source = r->text;
    item->fontFamily = font->family;
    return 1;
  }
  case LDTXWebWidgetTagFrameEmbed: {
    const LDTXWebWidgetFrameEmbed *r = &RECORDS(t, FrameEmbed)[index];
    item->kind = LDTXWebWidgetItemKindFrame;
    item->visible = r->visible;
    if (!placed(t, &r->place, item))
      return 0;
    item->source = r->frame;
    return 1;
  }
  case LDTXWebWidgetTagInkSkippingLine:
  case LDTXWebWidgetTagTextShadow:
  case LDTXWebWidgetTagEmphasisMark:
  case LDTXWebWidgetTagDashedBorder:
  case LDTXWebWidgetTagSideBorder:
  case LDTXWebWidgetTagRing:
  case LDTXWebWidgetTagGradient:
  case LDTXWebWidgetTagShadow:
  case LDTXWebWidgetTagInsetShadow:
  case LDTXWebWidgetTagBlurredFill:
  case LDTXWebWidgetTagWave:
  case LDTXWebWidgetTagPolygon:
    return paint(t, tag, index, item);
  default:
    return 0;
  }
}

size_t ldtx_web_widget_tables_flatten(const LDTXWebWidgetTables *t, LDTXWebWidgetItem *items, size_t capacity) {
  const LDTXWebWidgetTableStorage *order = &t->tables[LDTXWebWidgetTableOrder];
  const LDTXWebWidgetRun *runs = order->records;
  size_t count = 0;
  for (uint32_t k = 1; k < order->length; k++) {
    if (runs[k].op != LDTXWebWidgetOrderDraw)
      continue;
    for (uint32_t i = runs[k].first; i < runs[k].first + runs[k].count; i++) {
      LDTXWebWidgetItem item;
      if (!resolve(t, runs[k].tag, i, &item))
        continue;
      if (items) {
        if (count == capacity)
          return count;
        items[count] = item;
      }
      count++;
    }
  }
  return count;
}

void ldtx_web_widget_items_embed(LDTXWebWidgetItem *items, size_t count, const LDTXWebWidgetItem *frame,
                                 uint32_t stringBase, uint32_t glyphBase, uint32_t paintBase) {
  const float offset[6] = {1, 0, 0, 1, frame->x, frame->y};
  float toParent[6];
  multiply(frame->m, offset, toParent);
  static const float identity[6] = {1, 0, 0, 1, 0, 0};
  Cut cuts[3];
  size_t outer = 0;
  cuts[outer++] = cut(toParent, 0, 0, frame->w, frame->h, NULL);
  if (frame->hasClip)
    cuts[outer++] = cut(identity, frame->clip[0], frame->clip[1], frame->clip[2], frame->clip[3], frame->clipRadii);
  for (size_t i = 0; i < count; i++) {
    LDTXWebWidgetItem *it = &items[i];
    multiply(toParent, it->m, it->m);
    it->opacity *= frame->opacity;
    size_t n = outer;
    if (it->hasClip)
      cuts[n++] = cut(toParent, it->clip[0], it->clip[1], it->clip[2], it->clip[3], it->clipRadii);
    clip_to(it, cuts, n);
    if (it->kind == LDTXWebWidgetItemKindPaint)
      it->source += paintBase;
    else if (it->source != LDTX_WEB_WIDGET_NO_STRING)
      it->source += stringBase;
    if (it->fontFamily != LDTX_WEB_WIDGET_NO_STRING)
      it->fontFamily += stringBase;
    it->glyphStart += glyphBase;
  }
}
