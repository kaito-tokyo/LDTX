<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Video Component

**Web Widget** is a **Video Component** that renders a web page, such as a StreamElements widget, as an overlay. The page runs in WebKit with host-driven time, and LDTX draws the display list it captures from the page; WebKit's own pixels are not used. Its appearance belongs to the **Video Component**; its inclusion, order, position, and Scale belong to each **Program**'s **Video Layer**.

> [!NOTE]
> A Workspace with a **Web Widget layer** runs the page and draws it on every Canvas that shows the layer. The page runtime is described in [Web Widget](web-widget.md).

## Appearance

**Web Widget** has the following appearance settings.

- **URL:** the absolute `https` or `http` URL of the page.
- **Viewport:** the CSS layout viewport width and height, in CSS pixels. The page lays itself out for this viewport.
- **Frame Rate:** how many page frames are produced per second. An absent frame rate means 30 frames per second; the stored field stays absent across reads and saves until explicitly edited.
- **Loopback Access:** which loopback ports the page may reach with `fetch`: every port, the listed ports, or none. An absent access means every port; listed ports are kept while another access is chosen.
- **Capture Page Audio:** whether the audio the page plays goes to the Audio Mix. Absent means off, and the page is silent.

The intrinsic image size of a **Web Widget** is its viewport width × height, in Landscape Canvas pixels before layer scaling. One CSS pixel maps to one Landscape Canvas pixel at Scale 1.

A **Web Widget** cannot be used as a Vision input.

## Adding and Editing

Add a **Web Widget** with **Add video component...** in the Sidebar by choosing the **Web Widget** kind and entering its URL; the sheet accepts only a URL that saving accepts. A new **Web Widget** has a 1920 × 1080 viewport and no stored frame rate, so it runs at 30 frames per second.

Selecting the **Web Widget** in the Sidebar opens its Inspector:

- **Name**, **URL**, **Width** and **Height** edit the appearance. Values that saving would reject are explained below the field.
- **Custom Frame Rate** stores a frame rate, starting at 30. Turning it off removes the stored frame rate again.
- **Capture Page Audio** turns audio capture on. Turning it off removes the stored field.
- **Local Services** chooses the loopback access. **Ports** appears for **Listed Ports** and takes numbers separated by commas or spaces; ports that saving would reject are explained below the field.
- **Status** shows whether the saved page is loading, running, or failing to load and waiting to retry. It reads *Not running* until the **Web Widget** has been saved.
- **Reload** loads the saved page again right away, without waiting for a retry. It acts on the running page only and does not change the Workspace or its Undo history, so it stays available during output.
- **Delete** removes the **Web Widget** from the Workspace and from every **Program**, as for other **Video Components**, together with its audio gain and mute.

Appearance edits are Workspace edits with Undo and cannot be made during output. Like other **Video Component** changes, they reach the running page only after the Workspace is saved.

## Layer Placement

**Web Widget** uses the selected Canvas's **Program Video Layer** X, Y, and uniform Scale. X and Y are in that Canvas's logical coordinate space: **1920 × 1080** for Landscape and **1080 × 1920** for Portrait. The **Web Widget** component definition does not persist placement.

At Scale 1, a **Web Widget layer** covers its viewport width × height in Canvas pixels with its top-left corner at the layer's X and Y. Scale multiplies that extent. Like a Clock, the image is drawn at its intrinsic size and the compositor scales it; parts outside the Canvas are clipped.

Select the layer in the Video Layers editor to edit its X, Y and Scale in the Placement section, or drag its frame on the preview to move it and drag a corner to scale it. A **Web Widget layer** has no crop settings.

## Page Lifecycle

Each **Web Widget** component runs one page for the whole Workspace, so Landscape and Portrait show the same page state. The page starts when the component is saved and stops when the component is removed or the Workspace closes.

- While the layer is shown on any Canvas, the page produces a frame at its frame rate, and each frame is drawn and shown.
- While it is hidden everywhere, page time keeps running at the frame rate but nothing is drawn, so the page is up to date when it is shown again.
- Page time follows real time. A late frame is skipped rather than delayed.
- A page that fails to load, or that stops answering for ten frames in a row, is reloaded after 1, 2, 4 … seconds, up to a minute. The last frame stays on screen meanwhile.
- Changing the URL reloads the page. Changing the viewport lays the page out again without reloading it. Changing the frame rate changes only the pacing.

The page may navigate only to `https`, `http`, `data:` and `blob:` URLs, `about:blank` and `about:srcdoc`. Downloads, new windows, and camera and microphone access are refused. Media autoplay is refused unless the page's audio is captured.

## Audio

With **Capture Page Audio** on, the audio the page plays goes to the Audio Mix instead of the speakers. The **Web Widget** appears in the Audio Mix after the Audio Input Devices, by its name, and is mixed like one:

- **Mute** (Audio Mix): silences it in every mix it joins.
- **Monitor** (Audio Mix): whether it is heard in the Monitor. Like an Audio Input Device, it is off until selected.
- **Gain** (Inspector): one gain for every mix, stored with the Audio Input Device gains.
- **Landscape Mix**, **Portrait Mix** and **Twitch VOD Track** (Inspector): the mixes it joins. They are set before output starts.

The capture follows the saved Workspace. Turning it on or off loads the page again once the Workspace is saved. Media can play without a click while capture is on, since its sound reaches only the Audio Mix. The page can play up to four sounds at once (`AudioContext`s, or `<audio>` and `<video>` elements, which share one); further ones are silent until one ends. Gain and mute are kept while capture is off. WebKit sometimes stops a playing `<audio>` or `<video>` element, most often when a loop starts over; LDTX restarts it after about a second, so the sound can skip there and the page sees a pause.

The page's `fetch` calls to `http://localhost`, `*.localhost`, `127.0.0.1` and `[::1]` are sent by LDTX, so an `https` widget can reach a tool running on the Mac, such as a speech engine, which a browser would block as mixed content. LDTX sends them without the page's origin or cookies and does not follow redirects. **Local Services** in the **Web Widget** Inspector chooses which ports the page may reach: **All Ports**, the default; **Listed Ports**, the ports entered beside it, separated by commas or spaces; or **Denied**. Any script on the widget's page can use this, so with **All Ports** it can reach every HTTP service listening on the Mac's loopback. A change applies to the page's next request once the Workspace is saved, without reloading the page.

## Known Limitations

- Images are fetched again by LDTX from their URL, without the page's cookies, so images that need the page's login or are created in the page (`blob:` URLs) are not drawn. An image over 16 MiB or larger than 4096 × 4096 pixels is not drawn, and an animated image shows its first frame.
- Colors pass through the same RGB565 overlay boundary as Clock and Dynamic Text, so gradients and photographs band.
- Only `rgb()`, `rgba()`, `transparent`, `color(srgb …)` and `color(display-p3 …)` colors are drawn; other color syntax is drawn transparent.
- Text is drawn with the fonts installed on the Mac; web fonts the page loads are not used.
- Canvas, video, SVG and pseudo-element content is not drawn, as described in [Web Widget](web-widget.md).
- Without **Capture Page Audio**, the page plays no sound: Web Audio and `<audio>` elements do not run, so their sound reaches neither the speakers nor the Program mix.
- Media from another site that the site does not allow through CORS is silent even with **Capture Page Audio** on.
- Only `fetch` reaches the Mac's loopback over `http` from an `https` page; XMLHttpRequest, WebSocket, media elements and workers are still blocked as mixed content.

Changing **Web Widget appearance** updates every **Program** that uses it. Changing a **Web Widget layer**'s position, scale, or order affects only that **Program**.

## Validation

Saving a Workspace rejects a **Web Widget** unless all of the following hold.

| Field | Rule | Error |
| --- | --- | --- |
| `url` | Present and non-empty, parsed as an absolute URL whose scheme is `https` or `http` (case-insensitive) and which has a host. | `invalidWebWidgetURL` |
| `viewport_width`, `viewport_height` | Each present and in [1, 4096]. | `invalidWebWidgetGeometry` |
| `viewport_width` × `viewport_height` | At most 8,388,608 pixels, the same raster budget as Dynamic Text. 4K UHD fits; 4096 × 4096 does not. | `invalidWebWidgetGeometry` |
| `frame_rate` | Absent, or in [1, 60]. | `invalidWebWidgetFrameRate` |
| `loopback_fetch_access` | Absent, or a known mode. Absent and `UNSPECIFIED` mean all ports. | `invalidWebWidgetLoopbackFetch` |
| `loopback_fetch_ports` | Each in [1, 65535], none twice. Kept, and ignored, unless the mode is `LISTED_PORTS`. | `invalidWebWidgetLoopbackFetch` |

Relative URLs, URLs without a host, and other schemes such as `ftp`, `file`, and `javascript` are rejected.

## Terminology

- **Web Widget:** A **Video Component** that renders a web page as an overlay.
- **Web Widget appearance:** **Web Widget** settings stored with the **Video Component**: URL, viewport, frame rate, loopback access, and audio capture.
- **Web Widget layer:** A **Video Layer** that refers to a **Web Widget** component and supplies that **Program**'s X, Y, Scale, and order.
- **Video Component:** A reusable visual resource whose appearance and source configuration are defined by the **Workspace**.
- **Video Layer:** An ordered reference to a **Video Component** in a **Program**'s exactly-one **Video Track**.
