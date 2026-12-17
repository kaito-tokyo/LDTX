// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Version 16 of the Web Widget wire format ("LWW2"): a display list as typed tables of
// fixed-size records and an Ordering Array, specified in
// Packages/LDTXWebWidget/Sources/LDTXWebWidgetWire/docs/web-widget-wire-format.md.
// The structures below are the records as they travel, little-endian and packed in 4-byte words,
// so a table can be copied from a message as it is. They contain no pointers and can be shared
// with Metal shaders, which declare their floats as packed types.
//
// LDTX holds a list as `LDTXWebWidgetTables`: one array per table, whose record 0 is the table's
// default. `ldtx_web_widget_tables_measure` reads a message's header and section headers and
// says how long every table will be after it, so that the caller can make room;
// `ldtx_web_widget_tables_apply` validates the whole message and only then copies it in, a full
// message replacing the list and a delta patching it.
#ifndef LDTX_WEB_WIDGET_TABLES_H
#define LDTX_WEB_WIDGET_TABLES_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LDTX_WEB_WIDGET_TABLES_MAGIC 0x3257574Cu // the bytes "LWW2"
#define LDTX_WEB_WIDGET_TABLES_VERSION 16u
#define LDTX_WEB_WIDGET_TABLES_HEADER_SIZE 28u
#define LDTX_WEB_WIDGET_TABLES_SECTION_HEADER_SIZE 12u
/// Header flag: the message is a delta against the list of generation `base`.
#define LDTX_WEB_WIDGET_TABLES_FLAG_DELTA 1u
/// Section tag bit: the section patches its table, each record preceded by its u32 index.
#define LDTX_WEB_WIDGET_TABLES_PATCH 0x8000u
/// The transform reference's type is in its top 4 bits, the index in the low 28.
#define LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT 28u
#define LDTX_WEB_WIDGET_TRANSFORM_INDEX_MASK 0x0FFFFFFFu
#define LDTX_WEB_WIDGET_MAXIMUM_CLIP_DEPTH 32u
#define LDTX_WEB_WIDGET_MAXIMUM_GROUP_DEPTH 64u

/// Section tags. Bit 15 is never part of a tag: it marks a patch section.
typedef enum {
  LDTXWebWidgetTagTranslate = 0x01,
  LDTXWebWidgetTagAffine = 0x02,
  LDTXWebWidgetTagProjective = 0x03,
  LDTXWebWidgetTagClip = 0x04,
  LDTXWebWidgetTagRadii = 0x05,
  LDTXWebWidgetTagPlacement = 0x06,
  LDTXWebWidgetTagFont = 0x07,
  LDTXWebWidgetTagStops = 0x08,
  LDTXWebWidgetTagPoints = 0x09,
  LDTXWebWidgetTagGlyphs = 0x0A,
  LDTXWebWidgetTagFill = 0x10,
  LDTXWebWidgetTagInkSkippingLine = 0x11,
  LDTXWebWidgetTagBorder = 0x12,
  LDTXWebWidgetTagDashedBorder = 0x13,
  LDTXWebWidgetTagSideBorder = 0x14,
  LDTXWebWidgetTagRing = 0x15,
  LDTXWebWidgetTagImage = 0x16,
  LDTXWebWidgetTagTextLine = 0x17,
  LDTXWebWidgetTagTextShadow = 0x18,
  LDTXWebWidgetTagEmphasisMark = 0x19,
  LDTXWebWidgetTagGradient = 0x1A,
  LDTXWebWidgetTagShadow = 0x1B,
  LDTXWebWidgetTagInsetShadow = 0x1C,
  LDTXWebWidgetTagBlurredFill = 0x1D,
  LDTXWebWidgetTagWave = 0x1E,
  LDTXWebWidgetTagPolygon = 0x1F,
  LDTXWebWidgetTagFrameEmbed = 0x20,
  LDTXWebWidgetTagOrder = 0x30,
} LDTXWebWidgetTag;

/// Dense table numbers, the index of each table in `LDTXWebWidgetTables.tables`.
typedef enum {
  LDTXWebWidgetTableTranslate,
  LDTXWebWidgetTableAffine,
  LDTXWebWidgetTableProjective,
  LDTXWebWidgetTableClip,
  LDTXWebWidgetTableRadii,
  LDTXWebWidgetTablePlacement,
  LDTXWebWidgetTableFont,
  LDTXWebWidgetTableStops,
  LDTXWebWidgetTablePoints,
  LDTXWebWidgetTableGlyphs,
  LDTXWebWidgetTableFill,
  LDTXWebWidgetTableInkSkippingLine,
  LDTXWebWidgetTableBorder,
  LDTXWebWidgetTableDashedBorder,
  LDTXWebWidgetTableSideBorder,
  LDTXWebWidgetTableRing,
  LDTXWebWidgetTableImage,
  LDTXWebWidgetTableTextLine,
  LDTXWebWidgetTableTextShadow,
  LDTXWebWidgetTableEmphasisMark,
  LDTXWebWidgetTableGradient,
  LDTXWebWidgetTableShadow,
  LDTXWebWidgetTableInsetShadow,
  LDTXWebWidgetTableBlurredFill,
  LDTXWebWidgetTableWave,
  LDTXWebWidgetTablePolygon,
  LDTXWebWidgetTableFrameEmbed,
  LDTXWebWidgetTableOrder,
  LDTXWebWidgetTableCount,
} LDTXWebWidgetTable;

typedef enum {
  LDTXWebWidgetTransformTranslate = 0,
  LDTXWebWidgetTransformAffine = 1,
  LDTXWebWidgetTransformProjective = 2,
} LDTXWebWidgetTransformType;

typedef enum {
  LDTXWebWidgetOrderDraw = 0,
  LDTXWebWidgetOrderBeginGroup = 1,
  LDTXWebWidgetOrderEndGroup = 2,
} LDTXWebWidgetOrderOp;

typedef enum {
  LDTXWebWidgetCompositeSourceOver = 0,
  LDTXWebWidgetCompositeSourceIn = 1,
  LDTXWebWidgetCompositeDestinationIn = 2,
  LDTXWebWidgetCompositeMultiply = 3,
  LDTXWebWidgetCompositeScreen = 4,
} LDTXWebWidgetComposite;

typedef enum {
  LDTXWebWidgetGradientLinear = 0,
  LDTXWebWidgetGradientRadial = 1,
  LDTXWebWidgetGradientConic = 2,
} LDTXWebWidgetGradientShape;

/// Font style bits.
enum {
  LDTXWebWidgetFontItalic = 1,
  LDTXWebWidgetFontSmallCaps = 2,
  LDTXWebWidgetFontTabular = 4,
};

/// Text line and text shadow mode bits.
enum {
  LDTXWebWidgetTextTypeset = 1,
  LDTXWebWidgetTextUnsmoothed = 2,
  LDTXWebWidgetTextUpright = 4,
};

// Properties.

typedef struct {
  float tx, ty;
} LDTXWebWidgetTranslate;

typedef struct {
  float a, b, c, d, e, f;
} LDTXWebWidgetAffine;

/// Column-major.
typedef struct {
  float m[16];
} LDTXWebWidgetProjective;

/// Clip 0 is no clip. Its record is zero, a rectangle of no size, so a reader tests a clip's index
/// for 0 instead of reading clip 0 as a rectangle.
typedef struct {
  uint32_t transform;
  uint32_t parent;
  float x, y, w, h;
  uint32_t radii;
} LDTXWebWidgetClip;

/// Horizontal and vertical radius of the top left, top right, bottom right and bottom left
/// corners.
typedef struct {
  float r[8];
} LDTXWebWidgetRadii;

typedef struct {
  uint32_t transform;
  uint32_t clip;
  float opacity;
} LDTXWebWidgetPlacement;

typedef struct {
  uint32_t family;
  float size;
  uint16_t weight;
  uint8_t style;
  uint8_t reserved;
} LDTXWebWidgetFont;

// Pools.

typedef struct {
  uint32_t color;
  float offset;
} LDTXWebWidgetStop;

typedef struct {
  float x, y;
} LDTXWebWidgetPoint;

/// A glyph's left edge in the frame's untransformed CSS pixels, and how many UTF-16 code units
/// of its line's text it covers.
typedef struct {
  float x;
  uint8_t length;
  uint8_t reserved[3];
} LDTXWebWidgetGlyph;

// Content. Every record begins with its placement and its box.

typedef struct {
  uint32_t placement;
  float x, y, w, h;
} LDTXWebWidgetPlace;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  uint32_t radii;
} LDTXWebWidgetFill;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  uint32_t textLine;
} LDTXWebWidgetInkSkippingLine;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t radii;
  float width;
  uint32_t color;
  uint32_t background;
  uint8_t layered;
  uint8_t reserved[3];
} LDTXWebWidgetBorder;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t radii;
  float width;
  uint32_t color;
  uint32_t background;
  uint8_t dotted;
  uint8_t reserved[3];
} LDTXWebWidgetDashedBorder;

/// Widths and colors of the top, right, bottom and left sides.
typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t radii;
  float widths[4];
  uint32_t colors[4];
  uint32_t background;
  uint8_t seamed;
  uint8_t reserved[3];
} LDTXWebWidgetSideBorder;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t radii;
  float widths[4];
  uint32_t color;
  uint32_t background;
} LDTXWebWidgetRing;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t source;
  uint32_t radii;
  float tile[4];
} LDTXWebWidgetImage;

/// A text line, or a text shadow, whose `strokeOrBlur` is its blur.
typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t font;
  uint32_t color;
  uint32_t text;
  uint32_t glyphFirst;
  uint32_t glyphCount;
  float letterSpacing;
  float wordSpacing;
  float strokeOrBlur;
  uint8_t mode;
  uint8_t reserved[3];
} LDTXWebWidgetTextLine;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t font;
  uint32_t color;
  uint32_t mark;
  uint32_t cluster;
} LDTXWebWidgetEmphasisMark;

typedef struct {
  LDTXWebWidgetPlace place;
  float geometry[4];
  uint32_t stopFirst;
  uint32_t stopCount;
  uint8_t shape;
  uint8_t tiled;
  uint8_t reserved[2];
} LDTXWebWidgetGradient;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  uint32_t background;
  float blur, dx, dy, spread;
  uint32_t radii;
} LDTXWebWidgetShadow;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  float blur, dx, dy, spread;
  uint32_t radii;
} LDTXWebWidgetInsetShadow;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  float deviation;
} LDTXWebWidgetBlurredFill;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  float step;
  float amplitude;
} LDTXWebWidgetWave;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t color;
  uint32_t pointFirst;
  uint32_t pointCount;
} LDTXWebWidgetPolygon;

typedef struct {
  LDTXWebWidgetPlace place;
  uint32_t frame;
  uint8_t visible;
  uint8_t reserved[3];
} LDTXWebWidgetFrameEmbed;

// Order.

typedef struct {
  uint8_t op;
  uint8_t tag;
  uint8_t composite;
  uint8_t reserved;
  uint32_t first;
  uint32_t count;
} LDTXWebWidgetRun;

/// One table of a held list. `records` holds `capacity` records of the table's size; the first
/// `length` are the table, record 0 its default.
typedef struct {
  void *records;
  uint32_t length;
  uint32_t capacity;
} LDTXWebWidgetTableStorage;

/// A list as LDTX holds it. `generation` is 0 until a full message has been applied.
typedef struct {
  LDTXWebWidgetTableStorage tables[LDTXWebWidgetTableCount];
  uint32_t canvasColor;
  uint32_t frameCount;
  uint32_t generation;
} LDTXWebWidgetTables;

typedef struct {
  /// The most content records, summed over the content tables; also the most records of each
  /// property table and pool other than glyphs. The Order may have three times as many runs.
  uint32_t maximumItemCount;
  uint32_t maximumGlyphCount;
} LDTXWebWidgetTablesLimits;

typedef struct {
  uint32_t flags;
  uint32_t canvasColor;
  uint32_t frameCount;
  uint32_t generation;
  uint32_t base;
  /// Every table's length after the message, counting record 0.
  uint32_t lengths[LDTXWebWidgetTableCount];
} LDTXWebWidgetTablesMeasure;

/// The record size of a tag, or 0 if the version does not define it.
uint32_t ldtx_web_widget_tables_record_size(uint32_t tag);

/// The table of a tag, or LDTXWebWidgetTableCount if the version does not define it.
LDTXWebWidgetTable ldtx_web_widget_tables_table(uint32_t tag);

/// Reads the header and the section headers and checks the message's structure: the magic,
/// version and flags, every tag and record size, the kinds of section a full message or a delta
/// may hold, patch indices, lengths and limits. A delta is checked against `held`, which may be
/// NULL for a full message. Returns 0 and fills `measure`, or -1 on malformed input.
int ldtx_web_widget_tables_measure(const uint8_t *data, size_t length, const LDTXWebWidgetTables *held,
                                   LDTXWebWidgetTablesLimits limits, LDTXWebWidgetTablesMeasure *measure);

/// Validates the whole message against the list it applies to and then applies it: a full message
/// replaces every table, a delta patches `tables`. Strings are checked against `stringCount`,
/// the length of the string table after the message's strings are appended. Every table's
/// capacity must hold the length that `ldtx_web_widget_tables_measure` gave. Returns 0 on
/// success and -1 on malformed input or too little capacity, leaving `tables` unchanged.
int ldtx_web_widget_tables_apply(const uint8_t *data, size_t length, uint32_t stringCount,
                                 LDTXWebWidgetTablesLimits limits, LDTXWebWidgetTables *tables);

#ifdef __cplusplus
}
#endif

#endif
