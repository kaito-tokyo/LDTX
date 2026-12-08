// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include "LDTXWebWidgetTables.h"

#include <math.h>
#include <string.h>

#if !defined(__BYTE_ORDER__) || __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "The wire format is read in place, which needs a little-endian host."
#endif

// Each table is described by its tag and by one character per 4-byte word of its records,
// which says how the word is checked:
//
//   f  a finite float             n  a finite float, not negative   o  a float in 0 to 1
//   c  any u32 (a color)          S  a string index                 x  a frame index
//   T  a transform reference      C  a clip, 0 for none             R  radii, 0 for square
//   P  a placement, 0 the default F  a font, not 0                  L  a text line, not 0
//   G g  a glyph run (first, count)   K k  a stop run, at least one stop, offsets not decreasing
//   Q q  a point run, at least 3 points
//   1  a byte 0 or 1, then 3 zero bytes         7  a byte of bits 0 to 2, then 3 zero bytes
//   w  a font's u16 weight, u8 style (bits 0 to 2) and a zero byte
//   l  a glyph's u8 length and 3 zero bytes     r  a gradient's shape (0 to 2), tiled (0 or 1)
//                                                  and 2 zero bytes
//
// The Order's runs are checked apart. Every content record begins with "Pffnn".
#define PLACE "Pffnn"

typedef struct {
  uint32_t tag;
  const char *words;
  uint32_t size;
} TableInfo;

// A table's tag and descriptor, and its record size, 4 bytes per word of the descriptor.
#define TABLE(tag, words) {tag, words, (sizeof(words) - 1) * 4}

static const TableInfo kTables[LDTXWebWidgetTableCount] = {
    [LDTXWebWidgetTableTranslate] = TABLE(LDTXWebWidgetTagTranslate, "ff"),
    [LDTXWebWidgetTableAffine] = TABLE(LDTXWebWidgetTagAffine, "ffffff"),
    [LDTXWebWidgetTableProjective] = TABLE(LDTXWebWidgetTagProjective, "ffffffffffffffff"),
    [LDTXWebWidgetTableClip] = TABLE(LDTXWebWidgetTagClip, "TCffnnR"),
    [LDTXWebWidgetTableRadii] = TABLE(LDTXWebWidgetTagRadii, "nnnnnnnn"),
    [LDTXWebWidgetTablePlacement] = TABLE(LDTXWebWidgetTagPlacement, "TCo"),
    [LDTXWebWidgetTableFont] = TABLE(LDTXWebWidgetTagFont, "Snw"),
    [LDTXWebWidgetTableStops] = TABLE(LDTXWebWidgetTagStops, "cf"),
    [LDTXWebWidgetTablePoints] = TABLE(LDTXWebWidgetTagPoints, "ff"),
    [LDTXWebWidgetTableGlyphs] = TABLE(LDTXWebWidgetTagGlyphs, "fl"),
    [LDTXWebWidgetTableFill] = TABLE(LDTXWebWidgetTagFill, PLACE "cR"),
    [LDTXWebWidgetTableInkSkippingLine] = TABLE(LDTXWebWidgetTagInkSkippingLine, PLACE "cL"),
    [LDTXWebWidgetTableBorder] = TABLE(LDTXWebWidgetTagBorder, PLACE "Rncc1"),
    [LDTXWebWidgetTableDashedBorder] = TABLE(LDTXWebWidgetTagDashedBorder, PLACE "Rncc1"),
    [LDTXWebWidgetTableSideBorder] = TABLE(LDTXWebWidgetTagSideBorder, PLACE "Rnnnnccccc1"),
    [LDTXWebWidgetTableRing] = TABLE(LDTXWebWidgetTagRing, PLACE "Rnnnncc"),
    [LDTXWebWidgetTableImage] = TABLE(LDTXWebWidgetTagImage, PLACE "SRffnn"),
    [LDTXWebWidgetTableTextLine] = TABLE(LDTXWebWidgetTagTextLine, PLACE "FcSGgffn7"),
    [LDTXWebWidgetTableTextShadow] = TABLE(LDTXWebWidgetTagTextShadow, PLACE "FcSGgffn7"),
    [LDTXWebWidgetTableEmphasisMark] = TABLE(LDTXWebWidgetTagEmphasisMark, PLACE "FcSS"),
    [LDTXWebWidgetTableGradient] = TABLE(LDTXWebWidgetTagGradient, PLACE "ffffKkr"),
    [LDTXWebWidgetTableShadow] = TABLE(LDTXWebWidgetTagShadow, PLACE "ccnfffR"),
    [LDTXWebWidgetTableInsetShadow] = TABLE(LDTXWebWidgetTagInsetShadow, PLACE "cnfffR"),
    [LDTXWebWidgetTableBlurredFill] = TABLE(LDTXWebWidgetTagBlurredFill, PLACE "cn"),
    [LDTXWebWidgetTableWave] = TABLE(LDTXWebWidgetTagWave, PLACE "cnn"),
    [LDTXWebWidgetTablePolygon] = TABLE(LDTXWebWidgetTagPolygon, PLACE "cQq"),
    [LDTXWebWidgetTableFrameEmbed] = TABLE(LDTXWebWidgetTagFrameEmbed, PLACE "x1"),
    [LDTXWebWidgetTableOrder] = TABLE(LDTXWebWidgetTagOrder, "ccc"),
};

// The structures are the sizes the descriptors give; WireTablesTests checks both against the
// sizes of the specification, and reads back a record of every content type.
_Static_assert(sizeof(LDTXWebWidgetTranslate) == 8, "Translate");
_Static_assert(sizeof(LDTXWebWidgetAffine) == 24, "Affine");
_Static_assert(sizeof(LDTXWebWidgetProjective) == 64, "Projective");
_Static_assert(sizeof(LDTXWebWidgetClip) == 28, "Clip");
_Static_assert(sizeof(LDTXWebWidgetRadii) == 32, "Radii");
_Static_assert(sizeof(LDTXWebWidgetPlacement) == 12, "Placement");
_Static_assert(sizeof(LDTXWebWidgetFont) == 12, "Font");
_Static_assert(sizeof(LDTXWebWidgetStop) == 8, "Stop");
_Static_assert(sizeof(LDTXWebWidgetPoint) == 8, "Point");
_Static_assert(sizeof(LDTXWebWidgetGlyph) == 8, "Glyph");
_Static_assert(sizeof(LDTXWebWidgetPlace) == 20, "Place");
_Static_assert(sizeof(LDTXWebWidgetFill) == 28, "Fill");
_Static_assert(sizeof(LDTXWebWidgetInkSkippingLine) == 28, "InkSkippingLine");
_Static_assert(sizeof(LDTXWebWidgetBorder) == 40, "Border");
_Static_assert(sizeof(LDTXWebWidgetDashedBorder) == 40, "DashedBorder");
_Static_assert(sizeof(LDTXWebWidgetSideBorder) == 64, "SideBorder");
_Static_assert(sizeof(LDTXWebWidgetRing) == 48, "Ring");
_Static_assert(sizeof(LDTXWebWidgetImage) == 44, "Image");
_Static_assert(sizeof(LDTXWebWidgetTextLine) == 56, "TextLine");
_Static_assert(sizeof(LDTXWebWidgetEmphasisMark) == 36, "EmphasisMark");
_Static_assert(sizeof(LDTXWebWidgetGradient) == 48, "Gradient");
_Static_assert(sizeof(LDTXWebWidgetShadow) == 48, "Shadow");
_Static_assert(sizeof(LDTXWebWidgetInsetShadow) == 44, "InsetShadow");
_Static_assert(sizeof(LDTXWebWidgetBlurredFill) == 28, "BlurredFill");
_Static_assert(sizeof(LDTXWebWidgetWave) == 32, "Wave");
_Static_assert(sizeof(LDTXWebWidgetPolygon) == 32, "Polygon");
_Static_assert(sizeof(LDTXWebWidgetFrameEmbed) == 28, "FrameEmbed");
_Static_assert(sizeof(LDTXWebWidgetRun) == 12, "Run");

static int is_content(LDTXWebWidgetTable table) {
  return table >= LDTXWebWidgetTableFill && table <= LDTXWebWidgetTableFrameEmbed;
}

static int is_pool(LDTXWebWidgetTable table) {
  return table >= LDTXWebWidgetTableStops && table <= LDTXWebWidgetTableGlyphs;
}

LDTXWebWidgetTable ldtx_web_widget_tables_table(uint32_t tag) {
  for (int t = 0; t < LDTXWebWidgetTableCount; t++)
    if (kTables[t].tag == tag)
      return (LDTXWebWidgetTable)t;
  return LDTXWebWidgetTableCount;
}

uint32_t ldtx_web_widget_tables_record_size(uint32_t tag) {
  LDTXWebWidgetTable table = ldtx_web_widget_tables_table(tag);
  return table == LDTXWebWidgetTableCount ? 0 : kTables[table].size;
}

static inline uint32_t u32_at(const uint8_t *p) {
  uint32_t v;
  memcpy(&v, p, 4);
  return v;
}

static inline float f32_at(const uint8_t *p) {
  float v;
  memcpy(&v, p, 4);
  return v;
}

// What one section of a message holds.
typedef struct {
  const uint8_t *records; // the first record, or the first patch entry's index
  uint32_t count;
  uint32_t entrySize; // the record's size, plus 4 in a patch section
  uint8_t present, patch;
} Section;

typedef struct {
  LDTXWebWidgetTablesMeasure measure;
  Section sections[LDTXWebWidgetTableCount];
  // The list a delta applies to; NULL for a full message.
  const LDTXWebWidgetTables *held;
  uint32_t stringCount;
} Message;

static const LDTXWebWidgetPlacement kDefaultPlacement = {0, 0, 1};
static const uint8_t kZeros[64] = {0};

static const void *default_record(LDTXWebWidgetTable table) {
  return table == LDTXWebWidgetTablePlacement ? (const void *)&kDefaultPlacement : kZeros;
}

static uint32_t record_size(LDTXWebWidgetTable table) { return kTables[table].size; }

// The record at `index` of `table` as it will be after the message, or NULL if there is none.
static const uint8_t *lookup(const Message *m, LDTXWebWidgetTable table, uint32_t index) {
  if (index == 0)
    return default_record(table);
  const Section *s = &m->sections[table];
  if (s->present && !s->patch)
    return index <= s->count ? s->records + (size_t)(index - 1) * s->entrySize : NULL;
  if (s->present) {
    uint32_t low = 0, high = s->count;
    while (low < high) {
      uint32_t mid = low + (high - low) / 2;
      const uint8_t *entry = s->records + (size_t)mid * s->entrySize;
      uint32_t at = u32_at(entry);
      if (at == index)
        return entry + 4;
      if (at < index)
        low = mid + 1;
      else
        high = mid;
    }
  }
  if (m->held && index < m->held->tables[table].length)
    return (const uint8_t *)m->held->tables[table].records + (size_t)index * record_size(table);
  return NULL;
}

static int read_header(const uint8_t *data, size_t length, const LDTXWebWidgetTables *held,
                       LDTXWebWidgetTablesLimits limits, Message *m) {
  if (!data || length < LDTX_WEB_WIDGET_TABLES_HEADER_SIZE)
    return -1;
  memset(m, 0, sizeof *m);
  LDTXWebWidgetTablesMeasure *measure = &m->measure;
  uint32_t magic = u32_at(data), versionAndFlags = u32_at(data + 4);
  measure->flags = versionAndFlags >> 16;
  measure->canvasColor = u32_at(data + 8);
  measure->frameCount = u32_at(data + 12);
  measure->generation = u32_at(data + 16);
  measure->base = u32_at(data + 20);
  uint32_t sectionCount = u32_at(data + 24);
  int delta = measure->flags & LDTX_WEB_WIDGET_TABLES_FLAG_DELTA;
  if (magic != LDTX_WEB_WIDGET_TABLES_MAGIC || (versionAndFlags & 0xFFFF) != LDTX_WEB_WIDGET_TABLES_VERSION ||
      (measure->flags & ~LDTX_WEB_WIDGET_TABLES_FLAG_DELTA) || measure->generation == 0)
    return -1;
  if (delta) {
    if (!held || held->generation == 0 || measure->base != held->generation || measure->generation == measure->base ||
        measure->frameCount != held->frameCount)
      return -1;
    m->held = held;
  } else if (measure->base != 0) {
    return -1;
  }
  for (int t = 0; t < LDTXWebWidgetTableCount; t++) {
    m->sections[t].entrySize = record_size((LDTXWebWidgetTable)t);
    measure->lengths[t] = delta ? held->tables[t].length : 1;
  }

  size_t offset = LDTX_WEB_WIDGET_TABLES_HEADER_SIZE;
  for (uint32_t k = 0; k < sectionCount; k++) {
    if (length - offset < LDTX_WEB_WIDGET_TABLES_SECTION_HEADER_SIZE)
      return -1;
    const uint8_t *h = data + offset;
    uint32_t tagAndSize = u32_at(h), count = u32_at(h + 4), tableLength = u32_at(h + 8);
    uint32_t tag = tagAndSize & 0xFFFF, entrySize = tagAndSize >> 16;
    int patch = (tag & LDTX_WEB_WIDGET_TABLES_PATCH) != 0;
    LDTXWebWidgetTable table = ldtx_web_widget_tables_table(tag & ~LDTX_WEB_WIDGET_TABLES_PATCH);
    if (table == LDTXWebWidgetTableCount || m->sections[table].present)
      return -1;
    Section *s = &m->sections[table];
    if (entrySize != s->entrySize + (patch ? 4 : 0))
      return -1;
    offset += LDTX_WEB_WIDGET_TABLES_SECTION_HEADER_SIZE;
    if ((uint64_t)count * entrySize > length - offset)
      return -1;
    s->records = data + offset;
    s->count = count;
    s->entrySize = entrySize;
    s->present = 1;
    s->patch = (uint8_t)patch;
    offset += (size_t)count * entrySize;
    // A full message and a delta's Order are plain; everything else in a delta is a patch.
    if (patch != (delta && table != LDTXWebWidgetTableOrder))
      return -1;
    if (!patch) {
      if (tableLength != count + 1 || count == UINT32_MAX)
        return -1;
    } else {
      // Indices increase; each replaces a held record or appends one, and a pool only appends.
      uint32_t running = held->tables[table].length, previous = 0;
      for (uint32_t i = 0; i < count; i++) {
        uint32_t index = u32_at(s->records + (size_t)i * entrySize);
        if (index <= previous || index > running || (is_pool(table) && index != running))
          return -1;
        if (index == running)
          running++;
        previous = index;
      }
      if (tableLength != running)
        return -1;
    }
    measure->lengths[table] = tableLength;
  }
  if (offset != length)
    return -1;

  // Limits, counted without record 0.
  uint64_t content = 0;
  for (int t = 0; t < LDTXWebWidgetTableCount; t++) {
    uint64_t records = measure->lengths[t] - 1;
    if (is_content((LDTXWebWidgetTable)t))
      content += records;
    else if (t == LDTXWebWidgetTableGlyphs  ? records > limits.maximumGlyphCount
             : t == LDTXWebWidgetTableOrder ? records > (uint64_t)limits.maximumItemCount * 3
                                            : records > limits.maximumItemCount)
      return -1;
  }
  return content > limits.maximumItemCount ? -1 : 0;
}

// Checks a run of `count` records of `pool` from `first`.
static int pool_run(const Message *m, LDTXWebWidgetTable pool, uint32_t first, uint32_t count) {
  if (count == 0)
    return first == 0;
  return first >= 1 && (uint64_t)first + count <= m->measure.lengths[pool];
}

static int reference(const Message *m, LDTXWebWidgetTable table, uint32_t index, int zeroAllowed) {
  return (index != 0 || zeroAllowed) && index < m->measure.lengths[table];
}

static int transform(const Message *m, uint32_t ref) {
  uint32_t type = ref >> LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT, index = ref & LDTX_WEB_WIDGET_TRANSFORM_INDEX_MASK;
  switch (type) {
  case LDTXWebWidgetTransformTranslate:
    return reference(m, LDTXWebWidgetTableTranslate, index, 1);
  case LDTXWebWidgetTransformAffine:
    return reference(m, LDTXWebWidgetTableAffine, index, 0);
  case LDTXWebWidgetTransformProjective:
    return reference(m, LDTXWebWidgetTableProjective, index, 0);
  default:
    return 0;
  }
}

static int record_valid(const Message *m, const char *words, const uint8_t *r) {
  for (size_t k = 0; words[k]; k++) {
    const uint8_t *p = r + k * 4;
    uint32_t u = u32_at(p);
    float f = f32_at(p);
    int ok;
    switch (words[k]) {
    case 'f':
      ok = isfinite(f);
      break;
    case 'n':
      ok = isfinite(f) && f >= 0;
      break;
    case 'o':
      ok = f >= 0 && f <= 1;
      break;
    case 'c':
      ok = 1;
      break;
    case 'S':
      ok = u < m->stringCount;
      break;
    case 'x':
      ok = u < m->measure.frameCount;
      break;
    case 'T':
      ok = transform(m, u);
      break;
    case 'C':
      ok = reference(m, LDTXWebWidgetTableClip, u, 1);
      break;
    case 'R':
      ok = reference(m, LDTXWebWidgetTableRadii, u, 1);
      break;
    case 'P':
      ok = reference(m, LDTXWebWidgetTablePlacement, u, 1);
      break;
    case 'F':
      ok = reference(m, LDTXWebWidgetTableFont, u, 0);
      break;
    case 'L':
      ok = reference(m, LDTXWebWidgetTableTextLine, u, 0);
      break;
    case 'G':
      ok = pool_run(m, LDTXWebWidgetTableGlyphs, u, u32_at(p + 4));
      k++;
      break;
    case 'Q':
      ok = u32_at(p + 4) >= 3 && pool_run(m, LDTXWebWidgetTablePoints, u, u32_at(p + 4));
      k++;
      break;
    case 'K': {
      uint32_t count = u32_at(p + 4);
      ok = count >= 1 && pool_run(m, LDTXWebWidgetTableStops, u, count);
      float previous = -INFINITY;
      for (uint32_t i = 0; ok && i < count; i++) {
        const uint8_t *stop = lookup(m, LDTXWebWidgetTableStops, u + i);
        float offset = stop ? f32_at(stop + 4) : NAN;
        ok = offset >= previous;
        previous = offset;
      }
      k++;
      break;
    }
    case '1':
      ok = u <= 1;
      break;
    case '7':
      ok = u <= 7;
      break;
    case 'w':
      ok = (u >> 16) <= 7;
      break;
    case 'l':
      ok = u <= 0xFF;
      break;
    case 'r':
      ok = (u & 0xFF) <= 2 && (u >> 8) <= 1;
      break;
    default:
      ok = 0;
      break;
    }
    if (!ok)
      return 0;
  }
  return 1;
}

static int order_valid(const Message *m) {
  const Section *s = &m->sections[LDTXWebWidgetTableOrder];
  uint32_t depth = 0;
  for (uint32_t i = 0; i < s->count; i++) {
    LDTXWebWidgetRun run;
    memcpy(&run, s->records + (size_t)i * s->entrySize, sizeof run);
    if (run.reserved)
      return 0;
    switch (run.op) {
    case LDTXWebWidgetOrderDraw: {
      LDTXWebWidgetTable table = ldtx_web_widget_tables_table(run.tag);
      if (!is_content(table) || run.count == 0 || run.first == 0 ||
          (uint64_t)run.first + run.count > m->measure.lengths[table] || run.composite > LDTXWebWidgetCompositeScreen ||
          (depth == 0 &&
           (run.composite == LDTXWebWidgetCompositeSourceIn || run.composite == LDTXWebWidgetCompositeDestinationIn)))
        return 0;
      break;
    }
    case LDTXWebWidgetOrderBeginGroup:
      if (run.tag || run.composite || run.count || !reference(m, LDTXWebWidgetTablePlacement, run.first, 1) ||
          ++depth > LDTX_WEB_WIDGET_MAXIMUM_GROUP_DEPTH)
        return 0;
      break;
    case LDTXWebWidgetOrderEndGroup:
      if (run.tag || run.composite || run.count || run.first || depth == 0)
        return 0;
      depth--;
      break;
    default:
      return 0;
    }
  }
  return depth == 0;
}

// Checks what a record's descriptor cannot: a radial gradient's radii are not negative.
static int type_valid(LDTXWebWidgetTable table, const uint8_t *r) {
  if (table != LDTXWebWidgetTableGradient)
    return 1;
  LDTXWebWidgetGradient g;
  memcpy(&g, r, sizeof g);
  return g.shape != LDTXWebWidgetGradientRadial || (g.geometry[2] >= 0 && g.geometry[3] >= 0);
}

// Every text shadow is placed under a translation (H139). A patched placement can break it for a
// text shadow the message does not send, so every text shadow is checked.
static int text_shadows_valid(const Message *m) {
  uint32_t length = m->measure.lengths[LDTXWebWidgetTableTextShadow];
  for (uint32_t i = 1; i < length; i++) {
    const uint8_t *shadow = lookup(m, LDTXWebWidgetTableTextShadow, i);
    const uint8_t *placement = shadow ? lookup(m, LDTXWebWidgetTablePlacement, u32_at(shadow)) : NULL;
    if (!placement || u32_at(placement) >> LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT != LDTXWebWidgetTransformTranslate)
      return 0;
  }
  return 1;
}

static int clips_valid(const Message *m) {
  uint32_t length = m->measure.lengths[LDTXWebWidgetTableClip];
  for (uint32_t i = 1; i < length; i++) {
    uint32_t at = i;
    for (uint32_t depth = 0; at != 0; depth++) {
      const uint8_t *clip = lookup(m, LDTXWebWidgetTableClip, at);
      if (!clip || depth == LDTX_WEB_WIDGET_MAXIMUM_CLIP_DEPTH)
        return 0;
      at = u32_at(clip + 4);
    }
  }
  return 1;
}

int ldtx_web_widget_tables_measure(const uint8_t *data, size_t length, const LDTXWebWidgetTables *held,
                                   LDTXWebWidgetTablesLimits limits, LDTXWebWidgetTablesMeasure *measure) {
  Message m;
  if (!measure || read_header(data, length, held, limits, &m) != 0)
    return -1;
  *measure = m.measure;
  return 0;
}

int ldtx_web_widget_tables_apply(const uint8_t *data, size_t length, uint32_t stringCount,
                                 LDTXWebWidgetTablesLimits limits, LDTXWebWidgetTables *tables) {
  Message m;
  if (!tables || read_header(data, length, tables, limits, &m) != 0)
    return -1;
  m.stringCount = stringCount;
  for (int t = 0; t < LDTXWebWidgetTableCount; t++)
    if (tables->tables[t].capacity < m.measure.lengths[t] || !tables->tables[t].records)
      return -1;

  // Validate every record the message sends, then what depends on more than one record.
  for (int t = 0; t < LDTXWebWidgetTableCount; t++) {
    const Section *s = &m.sections[t];
    if (!s->present || t == LDTXWebWidgetTableOrder)
      continue;
    uint32_t skip = s->patch ? 4 : 0;
    for (uint32_t i = 0; i < s->count; i++)
      if (!record_valid(&m, kTables[t].words, s->records + (size_t)i * s->entrySize + skip) ||
          !type_valid((LDTXWebWidgetTable)t, s->records + (size_t)i * s->entrySize + skip))
        return -1;
  }
  if (m.sections[LDTXWebWidgetTableClip].present && !clips_valid(&m))
    return -1;
  if (m.sections[LDTXWebWidgetTableOrder].present && !order_valid(&m))
    return -1;
  if ((m.sections[LDTXWebWidgetTableTextShadow].present || m.sections[LDTXWebWidgetTablePlacement].present) &&
      !text_shadows_valid(&m))
    return -1;

  for (int t = 0; t < LDTXWebWidgetTableCount; t++) {
    const Section *s = &m.sections[t];
    LDTXWebWidgetTableStorage *storage = &tables->tables[t];
    uint32_t size = record_size((LDTXWebWidgetTable)t);
    uint8_t *records = storage->records;
    if (!s->patch) {
      if (!m.held || s->present) {
        memcpy(records, default_record((LDTXWebWidgetTable)t), size);
        if (s->count)
          memcpy(records + size, s->records, (size_t)s->count * size);
      }
    } else {
      for (uint32_t i = 0; i < s->count; i++) {
        const uint8_t *entry = s->records + (size_t)i * s->entrySize;
        memcpy(records + (size_t)u32_at(entry) * size, entry + 4, size);
      }
    }
    storage->length = m.measure.lengths[t];
  }
  tables->canvasColor = m.measure.canvasColor;
  tables->frameCount = m.measure.frameCount;
  tables->generation = m.measure.generation;
  return 0;
}
