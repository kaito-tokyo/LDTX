// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include "LDTXWebWidgetWire.h"

#include <math.h>
#include <string.h>

enum {
  kHeaderSize = 24,
  kFrameSize = 45,
  kItemMinimumSize = 46,
  kGlyphSize = 5,
  kDeltaHeaderSize = 24,
  kDeltaEntrySize = 32,
};

typedef struct {
  const uint8_t *p, *end;
  int bad;
} Reader;

static inline int need(Reader *r, size_t n) {
  if ((size_t)(r->end - r->p) < n)
    r->bad = 1;
  return !r->bad;
}

static inline float f32(Reader *r) {
  float v = 0;
  if (need(r, 4)) {
    memcpy(&v, r->p, 4);
    r->p += 4;
  }
  return isfinite(v) ? v : (r->bad = 1, 0);
}

static inline uint32_t u32(Reader *r) {
  uint32_t v = 0;
  if (need(r, 4)) {
    memcpy(&v, r->p, 4);
    r->p += 4;
  }
  return v;
}

static inline uint16_t u16(Reader *r) {
  uint16_t v = 0;
  if (need(r, 2)) {
    memcpy(&v, r->p, 2);
    r->p += 2;
  }
  return v;
}

static inline uint8_t u8(Reader *r) { return need(r, 1) ? *r->p++ : 0; }

static inline uint32_t string(Reader *r, uint32_t count) {
  uint32_t v = u32(r);
  if (v != LDTX_WEB_WIDGET_NO_STRING && v >= count)
    r->bad = 1;
  return v;
}

static void matrix(Reader *r, float m[6]) {
  for (int k = 0; k < 6; k++)
    m[k] = f32(r);
}

int ldtx_web_widget_wire_read_header(const uint8_t *data, size_t length, LDTXWebWidgetWireHeader *header) {
  Reader r = {data, data + length, 0};
  if (!data || !header || length < kHeaderSize)
    return -1;
  uint32_t magic = u32(&r), version = u32(&r);
  if (magic != LDTX_WEB_WIDGET_WIRE_MAGIC || version != LDTX_WEB_WIDGET_WIRE_VERSION)
    return -1;
  header->itemCount = u32(&r);
  header->glyphCount = u32(&r);
  header->frameCount = u32(&r);
  header->canvasColor = u32(&r);
  // Every record has a minimum size, so counts larger than the payload are rejected before the
  // caller allocates for them.
  size_t body = length - kHeaderSize;
  if ((uint64_t)header->frameCount * kFrameSize + (uint64_t)header->itemCount * kItemMinimumSize +
          (uint64_t)header->glyphCount * kGlyphSize >
      body)
    return -1;
  return 0;
}

int ldtx_web_widget_wire_is_delta(const uint8_t *data, size_t length) {
  uint32_t magic = 0;
  if (!data || length < 4)
    return 0;
  memcpy(&magic, data, 4);
  return magic == LDTX_WEB_WIDGET_WIRE_DELTA_MAGIC;
}

// Reads one delta entry; returns its index, or UINT32_MAX if it is out of range or not finite.
static uint32_t delta_entry(Reader *r, size_t count, float m[6], float *opacity) {
  uint32_t index = u32(r);
  matrix(r, m);
  *opacity = f32(r);
  return r->bad || index >= count ? UINT32_MAX : index;
}

int ldtx_web_widget_wire_apply_delta(const uint8_t *data, size_t length, LDTXWebWidgetItem *items, size_t itemCount,
                                     LDTXWebWidgetFrameEmbedding *frames, size_t frameCount) {
  Reader r = {data, data + length, 0};
  if (!data || length < kDeltaHeaderSize || (itemCount && !items) || (frameCount && !frames))
    return -1;
  uint32_t magic = u32(&r), version = u32(&r), listItems = u32(&r), listFrames = u32(&r);
  uint32_t changedItems = u32(&r), changedFrames = u32(&r);
  if (magic != LDTX_WEB_WIDGET_WIRE_DELTA_MAGIC || version != LDTX_WEB_WIDGET_WIRE_VERSION || listItems != itemCount ||
      listFrames != frameCount ||
      (uint64_t)kDeltaHeaderSize + ((uint64_t)changedItems + changedFrames) * kDeltaEntrySize != length)
    return -1;
  float m[6], opacity;
  // Validate everything, then apply in a second pass.
  for (int apply = 0; apply < 2; apply++) {
    r.p = data + kDeltaHeaderSize;
    for (uint32_t i = 0; i < changedItems + changedFrames; i++) {
      int isItem = i < changedItems;
      uint32_t index = delta_entry(&r, isItem ? itemCount : frameCount, m, &opacity);
      if (index == UINT32_MAX)
        return -1;
      if (!apply)
        continue;
      float *target = isItem ? items[index].m : frames[index].m;
      memcpy(target, m, sizeof m);
      if (isItem)
        items[index].opacity = opacity;
      else
        frames[index].opacity = opacity;
    }
  }
  return 0;
}

int ldtx_web_widget_wire_decode(const uint8_t *data, size_t length, uint32_t stringCount, LDTXWebWidgetItem *items,
                                size_t itemCapacity, LDTXWebWidgetGlyph *glyphs, size_t glyphCapacity,
                                LDTXWebWidgetFrameEmbedding *frames, size_t frameCapacity) {
  LDTXWebWidgetWireHeader header;
  if (ldtx_web_widget_wire_read_header(data, length, &header) != 0)
    return -1;
  if (header.canvasColor != LDTX_WEB_WIDGET_NO_STRING && header.canvasColor >= stringCount)
    return -1;
  if (header.itemCount > itemCapacity || header.glyphCount > glyphCapacity || header.frameCount > frameCapacity)
    return -1;
  Reader r = {data + kHeaderSize, data + length, 0};

  for (uint32_t i = 0; i < header.frameCount; i++) {
    LDTXWebWidgetFrameEmbedding *f = &frames[i];
    memset(f, 0, sizeof *f);
    matrix(&r, f->m);
    f->x = f32(&r);
    f->y = f32(&r);
    f->w = f32(&r);
    f->h = f32(&r);
    f->opacity = f32(&r);
    f->visible = u8(&r) != 0;
  }

  uint32_t g = 0;
  // Where each open group ends, innermost last; groups nest at most this deep.
  uint32_t ends[64];
  int open = 0;
  for (uint32_t i = 0; i < header.itemCount && !r.bad; i++) {
    while (open > 0 && ends[open - 1] == i)
      open--;
    LDTXWebWidgetItem *it = &items[i];
    memset(it, 0, sizeof *it);
    it->fill = it->border = it->source = it->fontFamily = LDTX_WEB_WIDGET_NO_STRING;
    it->sideColors[0] = it->sideColors[1] = it->sideColors[2] = LDTX_WEB_WIDGET_NO_STRING;
    it->kind = u8(&r);
    matrix(&r, it->m);
    it->x = f32(&r);
    it->y = f32(&r);
    it->w = f32(&r);
    it->h = f32(&r);
    it->opacity = f32(&r);
    uint8_t flags = u8(&r);
    if ((flags & 3) == 2 || (flags & 192) == 192)
      return -1;
    if (flags & 1) {
      for (int k = 0; k < 4; k++)
        it->clip[k] = f32(&r);
      if (!(it->clip[2] >= 0 && it->clip[3] >= 0))
        return -1;
      it->hasClip = 1;
    }
    if (flags & 2) {
      for (int k = 0; k < 4; k++) {
        it->clipRadii[k] = f32(&r);
        if (!(it->clipRadii[k] >= 0))
          return -1;
      }
    }
    it->mitered = (flags >> 3) & 1;
    it->layered = (flags >> 4) & 1;
    it->tiled = (flags >> 5) & 1;
    it->radial = (flags >> 6) & 1;
    if (it->kind == LDTXWebWidgetItemKindBox) {
      it->blend = it->radial;
      it->radial = 0;
      it->skipsInk = it->tiled;
      it->tiled = 0;
    } else if (it->kind == LDTXWebWidgetItemKindShadow) {
      it->inner = it->radial;
      it->radial = 0;
    }
    it->conic = (flags >> 7) & 1;
    if (it->kind == LDTXWebWidgetItemKindBox) {
      it->seamed = it->conic;
      it->conic = 0;
    }
    if (flags & 4) {
      for (int k = 0; k < 4; k++) {
        it->radii[k] = f32(&r);
        if (!(it->radii[k] >= 0))
          return -1;
      }
    }
    switch (it->kind) {
    case LDTXWebWidgetItemKindBox:
      it->fill = string(&r, stringCount);
      it->radius = f32(&r);
      it->radiusY = f32(&r);
      if (!(it->radiusY >= 0))
        return -1;
      it->borderWidth = f32(&r);
      it->border = string(&r, stringCount);
      if (it->mitered)
        for (int k = 0; k < 3; k++) {
          it->sideColors[k] = string(&r, stringCount);
          if (it->sideColors[k] == LDTX_WEB_WIDGET_NO_STRING)
            return -1;
        }
      // A box that blends names its mode: 1 multiply, 2 screen.
      if (it->blend) {
        it->blend = u8(&r);
        if (it->blend < 1 || it->blend > 2)
          return -1;
      }
      break;
    case LDTXWebWidgetItemKindImage:
      it->source = string(&r, stringCount);
      it->radius = f32(&r);
      if (it->tiled) {
        for (int k = 0; k < 4; k++)
          it->gradient[k] = f32(&r);
        if (!(it->gradient[2] > 0 && it->gradient[3] > 0))
          return -1;
      }
      break;
    case LDTXWebWidgetItemKindText: {
      it->fontFamily = string(&r, stringCount);
      it->fontSize = f32(&r);
      it->fontWeight = u16(&r);
      uint8_t style = u8(&r);
      it->italic = style & 1;
      it->typeset = (style >> 1) & 1;
      it->tabular = (style >> 3) & 1;
      it->unsmoothed = (style >> 5) & 1;
      it->upright = (style >> 6) & 1;
      it->smallCaps = (style >> 7) & 1;
      uint8_t marks = u8(&r);
      if (marks > 1)
        return -1;
      it->emphasis = marks;
      it->letterSpacing = f32(&r);
      it->wordSpacing = f32(&r);
      if (style & 4) {
        it->shadow[0] = f32(&r);
        if (!(it->shadow[0] > 0 && it->shadow[0] <= 1000))
          return -1;
      }
      if (style & 16) {
        it->shadow[1] = f32(&r);
        if (!(it->shadow[1] > 0 && it->shadow[1] <= 1000))
          return -1;
      }
      it->fill = string(&r, stringCount);
      it->source = string(&r, stringCount);
      uint32_t n = u32(&r);
      if (r.bad || n > header.glyphCount - g)
        return -1;
      it->glyphStart = g;
      it->glyphCount = n;
      for (uint32_t k = 0; k < n; k++, g++) {
        memset(&glyphs[g], 0, sizeof glyphs[g]);
        glyphs[g].x = f32(&r);
        glyphs[g].length = u8(&r);
      }
      break;
    }
    case LDTXWebWidgetItemKindGradient: {
      it->source = string(&r, stringCount);
      if (it->source == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      for (int k = 0; k < 4; k++)
        it->gradient[k] = f32(&r);
      uint8_t composite = u8(&r);
      if (composite > 2)
        return -1;
      it->blend = composite ? composite + 2 : 0;
      break;
    }
    case LDTXWebWidgetItemKindShadow:
      it->fill = string(&r, stringCount);
      it->border = string(&r, stringCount);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING || it->border == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      for (int k = 0; k < 4; k++)
        it->shadow[k] = f32(&r);
      it->radiusY = f32(&r);
      if (!(it->shadow[0] >= 0) || !(it->radiusY >= 0))
        return -1;
      break;
    case LDTXWebWidgetItemKindWave:
      it->fill = string(&r, stringCount);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      it->shadow[0] = f32(&r);
      it->shadow[1] = f32(&r);
      if (!(it->shadow[0] > 0 && it->shadow[0] <= 1000 && it->shadow[1] >= 0 && it->shadow[1] <= 1000))
        return -1;
      break;
    case LDTXWebWidgetItemKindBlur:
      it->fill = string(&r, stringCount);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      it->shadow[0] = f32(&r);
      if (!(it->shadow[0] > 0 && it->shadow[0] <= 1000))
        return -1;
      break;
    case LDTXWebWidgetItemKindPath:
      it->fill = string(&r, stringCount);
      it->source = string(&r, stringCount);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING || it->source == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      break;
    case LDTXWebWidgetItemKindDashedBorder:
      it->fill = string(&r, stringCount);
      it->border = string(&r, stringCount);
      it->radius = f32(&r);
      it->borderWidth = f32(&r);
      it->dotted = u8(&r);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING || it->dotted > 1 ||
          !(it->borderWidth > 0 && it->radius > it->borderWidth && it->radius <= 10000))
        return -1;
      break;
    case LDTXWebWidgetItemKindRing:
      it->fill = string(&r, stringCount);
      it->border = string(&r, stringCount);
      for (int k = 0; k < 4; k++)
        it->shadow[k] = f32(&r);
      if (it->fill == LDTX_WEB_WIDGET_NO_STRING)
        return -1;
      for (int k = 0; k < 4; k++)
        if (!(it->shadow[k] >= 0 && it->shadow[k] <= 10000))
          return -1;
      break;
    case LDTXWebWidgetItemKindGroup: {
      uint32_t n = u32(&r);
      uint64_t end = (uint64_t)i + 1 + n;
      if (r.bad || end > header.itemCount || (open > 0 && end > ends[open - 1]) ||
          open == (int)(sizeof ends / sizeof ends[0]))
        return -1;
      it->glyphCount = n;
      ends[open++] = (uint32_t)end;
      break;
    }
    default:
      return -1;
    }
  }
  if (r.bad || g != header.glyphCount || r.p != r.end)
    return -1;
  return 0;
}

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

void ldtx_web_widget_items_embed(LDTXWebWidgetItem *items, size_t count, const LDTXWebWidgetFrameEmbedding *e,
                                 uint32_t stringBase, uint32_t glyphBase) {
  const float offset[6] = {1, 0, 0, 1, e->x, e->y};
  float toParent[6];
  multiply(e->m, offset, toParent);
  float box[4];
  bounds(toParent, 0, 0, e->w, e->h, box);
  // Items in a group have opacity relative to it, so only the outermost items take the frame's.
  size_t groupEnd = 0;
  for (size_t i = 0; i < count; i++) {
    LDTXWebWidgetItem *it = &items[i];
    multiply(toParent, it->m, it->m);
    if (i >= groupEnd) {
      it->opacity *= e->opacity;
      if (it->kind == LDTXWebWidgetItemKindGroup)
        groupEnd = i + 1 + it->glyphCount;
    }
    float clip[4] = {box[0], box[1], box[2], box[3]};
    if (it->hasClip) {
      float inner[4];
      bounds(toParent, it->clip[0], it->clip[1], it->clip[2], it->clip[3], inner);
      float x0 = fmaxf(clip[0], inner[0]), y0 = fmaxf(clip[1], inner[1]);
      float x1 = fminf(clip[0] + clip[2], inner[0] + inner[2]);
      float y1 = fminf(clip[1] + clip[3], inner[1] + inner[3]);
      clip[0] = x0;
      clip[1] = y0;
      clip[2] = fmaxf(0, x1 - x0);
      clip[3] = fmaxf(0, y1 - y0);
      // A rounded clip's radii scale with the embedding.
      float scale = sqrtf(fabsf(toParent[0] * toParent[3] - toParent[1] * toParent[2]));
      for (int k = 0; k < 4; k++)
        it->clipRadii[k] *= scale;
    }
    memcpy(it->clip, clip, sizeof clip);
    it->hasClip = 1;
    uint32_t *strings[7] = {&it->fill,          &it->border,        &it->source,       &it->fontFamily,
                            &it->sideColors[0], &it->sideColors[1], &it->sideColors[2]};
    for (int k = 0; k < 7; k++)
      if (*strings[k] != LDTX_WEB_WIDGET_NO_STRING)
        *strings[k] += stringBase;
    it->glyphStart += glyphBase;
  }
}
