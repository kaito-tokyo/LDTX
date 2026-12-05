<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Video Component

**Web Widget** is a **Video Component** that renders a web page, such as a StreamElements widget, as an overlay. The page runs in WebKit with host-driven time, and LDTX draws the display list it captures from the page; WebKit's own pixels are not used. Its appearance belongs to the **Video Component**; its inclusion, order, position, and Scale belong to each **Program**'s **Video Layer**.

> [!NOTE]
> Programs place **Web Widget layers**, but no page is run or drawn yet, so a **Web Widget layer** currently draws nothing. The page runtime is described in [Web Widget](../web-widget.md).

## Appearance

**Web Widget** has the following appearance settings.

- **URL:** the absolute `https` or `http` URL of the page.
- **Viewport:** the CSS layout viewport width and height, in CSS pixels. The page lays itself out for this viewport.
- **Frame Rate:** how many page frames are produced per second. An absent frame rate means 30 frames per second; the stored field stays absent across reads and saves until explicitly edited.

The intrinsic image size of a **Web Widget** is its viewport width × height, in Landscape Canvas pixels before layer scaling. One CSS pixel maps to one Landscape Canvas pixel at Scale 1.

A **Web Widget** cannot be used as a Vision input.

## Layer Placement

**Web Widget** uses the selected Canvas's **Program Video Layer** X, Y, and uniform Scale. X and Y are in that Canvas's logical coordinate space: **1920 × 1080** for Landscape and **1080 × 1920** for Portrait. The **Web Widget** component definition does not persist placement.

At Scale 1, a **Web Widget layer** covers its viewport width × height in Canvas pixels with its top-left corner at the layer's X and Y. Scale multiplies that extent. Like a Clock, the image is drawn at its intrinsic size and the compositor scales it; parts outside the Canvas are clipped.

Changing **Web Widget appearance** updates every **Program** that uses it. Changing a **Web Widget layer**'s position, scale, or order affects only that **Program**.

## Validation

Saving a Workspace rejects a **Web Widget** unless all of the following hold.

| Field | Rule | Error |
| --- | --- | --- |
| `url` | Present and non-empty, parsed as an absolute URL whose scheme is `https` or `http` (case-insensitive) and which has a host. | `invalidWebWidgetURL` |
| `viewport_width`, `viewport_height` | Each present and in [1, 4096]. | `invalidWebWidgetGeometry` |
| `viewport_width` × `viewport_height` | At most 8,388,608 pixels, the same raster budget as Dynamic Text. 4K UHD fits; 4096 × 4096 does not. | `invalidWebWidgetGeometry` |
| `frame_rate` | Absent, or in [1, 60]. | `invalidWebWidgetFrameRate` |

Relative URLs, URLs without a host, and other schemes such as `ftp`, `file`, and `javascript` are rejected.

## Terminology

- **Web Widget:** A **Video Component** that renders a web page as an overlay.
- **Web Widget appearance:** **Web Widget** settings stored with the **Video Component**: URL, viewport, and frame rate.
- **Web Widget layer:** A **Video Layer** that refers to a **Web Widget** component and supplies that **Program**'s X, Y, Scale, and order.
- **Video Component:** A reusable visual resource whose appearance and source configuration are defined by the **Workspace**.
- **Video Layer:** An ordered reference to a **Video Component** in a **Program**'s exactly-one **Video Track**.
