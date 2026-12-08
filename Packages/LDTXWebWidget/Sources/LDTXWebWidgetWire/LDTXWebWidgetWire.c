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

/// Intersects clip rectangle `clip` with `other`, both (x, y, w, h).
static void intersect(float clip[4], const float other[4]) {
  float x0 = fmaxf(clip[0], other[0]), y0 = fmaxf(clip[1], other[1]);
  float x1 = fminf(clip[0] + clip[2], other[0] + other[2]);
  float y1 = fminf(clip[1] + clip[3], other[1] + other[3]);
  clip[0] = x0;
  clip[1] = y0;
  clip[2] = fmaxf(0, x1 - x0);
  clip[3] = fmaxf(0, y1 - y0);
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

/// Places `item` as `place` says: its transform, box, opacity and the bounding box of its clip
/// chain. Returns 0 if it is not drawn.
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
  for (uint32_t index = placement->clip; index != 0;) {
    const LDTXWebWidgetClip *clip = &RECORDS(t, Clip)[index];
    float m[6], box[4];
    if (!transform(t, clip->transform, m))
      return 0;
    bounds(m, clip->x, clip->y, clip->w, clip->h, box);
    if (item->hasClip)
      intersect(item->clip, box);
    else
      memcpy(item->clip, box, sizeof box);
    item->hasClip = 1;
    index = clip->parent;
  }
  return 1;
}

/// The horizontal radius of the top left corner, which is all that LDTX draws of radii yet.
static float radius(const LDTXWebWidgetTables *t, uint32_t radii) { return RECORDS(t, Radii)[radii].r[0]; }

/// Resolves content record `index` of the table of `tag` into `item`. Returns 0 if it is not drawn.
static int resolve(const LDTXWebWidgetTables *t, uint8_t tag, uint32_t index, LDTXWebWidgetItem *item) {
  memset(item, 0, sizeof *item);
  switch (tag) {
  case LDTXWebWidgetTagFill: {
    const LDTXWebWidgetFill *r = &RECORDS(t, Fill)[index];
    item->kind = LDTXWebWidgetItemKindBox;
    item->fill = r->color;
    item->radius = radius(t, r->radii);
    return placed(t, &r->place, item);
  }
  case LDTXWebWidgetTagBorder: {
    const LDTXWebWidgetBorder *r = &RECORDS(t, Border)[index];
    item->kind = LDTXWebWidgetItemKindBox;
    item->fill = r->background;
    item->border = r->color;
    item->borderWidth = r->width;
    item->radius = radius(t, r->radii);
    return placed(t, &r->place, item);
  }
  case LDTXWebWidgetTagImage: {
    const LDTXWebWidgetImage *r = &RECORDS(t, Image)[index];
    item->kind = LDTXWebWidgetItemKindImage;
    item->radius = radius(t, r->radii);
    if (!placed(t, &r->place, item))
      return 0;
    item->source = r->source;
    return 1;
  }
  case LDTXWebWidgetTagTextLine: {
    const LDTXWebWidgetTextLine *r = &RECORDS(t, TextLine)[index];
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
                                 uint32_t stringBase, uint32_t glyphBase) {
  const float offset[6] = {1, 0, 0, 1, frame->x, frame->y};
  float toParent[6];
  multiply(frame->m, offset, toParent);
  float box[4];
  bounds(toParent, 0, 0, frame->w, frame->h, box);
  if (frame->hasClip)
    intersect(box, frame->clip);
  for (size_t i = 0; i < count; i++) {
    LDTXWebWidgetItem *it = &items[i];
    multiply(toParent, it->m, it->m);
    it->opacity *= frame->opacity;
    float clip[4] = {box[0], box[1], box[2], box[3]};
    if (it->hasClip) {
      float inner[4];
      bounds(toParent, it->clip[0], it->clip[1], it->clip[2], it->clip[3], inner);
      intersect(clip, inner);
    }
    memcpy(it->clip, clip, sizeof clip);
    it->hasClip = 1;
    if (it->source != LDTX_WEB_WIDGET_NO_STRING)
      it->source += stringBase;
    if (it->fontFamily != LDTX_WEB_WIDGET_NO_STRING)
      it->fontFamily += stringBase;
    it->glyphStart += glyphBase;
  }
}
