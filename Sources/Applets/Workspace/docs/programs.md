<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Programs

A **Program** is a reusable output composition in a **Workspace**. Its responsibility is to choose and combine **Workspace resources**, specify the final screen composition, and manage audio-mixing settings. It is expressed as a collection of **Output Tracks**: one **Video Track**, one or more **Audio Tracks**, and future **Aux Tracks** such as timecode and captions. The selected **Program** is used for **Preview**, recording, and streaming. A **Workspace** can contain multiple **Programs**; selecting one does not change the **Program Definition** of the others.

Every **Program** has exactly one **Video Track**. A **Program** is therefore one final visual composition, not a collection of alternate video outputs. When a **Workspace** needs a different visual composition, it defines another **Program** and sets that **Program** as the **Active Program**.

## Active Program and Outputs

At any time, the application selects exactly one **Active Program**. Every **Output** adopts that same **Active Program**; **Outputs** do not choose independent **Programs**. Recording and streaming are both **Output** types and consume the **Active Program**'s final video and audio composition.

**Preview** displays a video spy of the **Active Program**'s **Video Track**. **Monitor** independently spies every audio device whose monitor setting is enabled and plays it with near-zero latency. Both are observation surfaces, not **Outputs**: neither creates an **Output** graph or changes the **Program** used by recording or streaming. Unlike **Preview**, **Monitor** does not necessarily depend on the **Active Program**.

To switch to a different visual composition during an **Output Session**, select a different **Program** as the **Active Program**.

## Output Tracks and Workspace Resources

**Output Tracks** express how a **Program** fulfills those responsibilities. A **Workspace** defines reusable resources; **Output Tracks** do not own duplicate source or appearance definitions. They refer to **Workspace resources** and apply **Program**-specific screen-composition and audio-mixing settings.

| **Output Track** | Role | Current resource examples |
| --- | --- | --- |
| **Video Track** | Composes the visual output in order. | **Video Components** |
| **Audio Tracks** | Mix one or more audio sources into **Program** output. | **Input Devices** and audio channels |
| **Aux Tracks** | Add non-primary output information. | Future timecode and caption resources |

The **Video Track** editor is named **Video Layers**. Each **Program** has exactly one **Video Track**. Physical output destination selection and placement are the responsibility of an **Output Service**, not of a **Program** or its **Video Track**.

## Program Definition, Workspace Definition, and Preferences

A loaded `.ldtxworkspace` is represented by its Workspace v4 model and runtime state. The persisted `WorkspaceDefinitionV4` and `WorkspacePreferencesV4` protobuf messages are stored in separate package files and coordinated by the Workspace Store and Controller.

**Program** state is deliberately split between the two halves.

A **Program Definition** is the source code for the **Program**'s render graph: its **Output Track** topology, selected reusable resources, and fixed composition structure. The application compiles it into the runtime pipeline. Changing a **Program Definition** can require that pipeline to be rebuilt, so it is intentionally not the surface for frequent operational changes. This boundary is a performance property, not merely a storage convention.

**Preferences** are the operational parameters supplied to that already-defined pipeline, such as **Video Layer** order and placement, video visibility, audio gains, audio mute state, and the mixes each audio source joins. They can change without redefining the pipeline's structure.

| State | Owner | Examples |
| --- | --- | --- |
| **Output Track** topology and reusable **Workspace resources** | **WorkspaceDefinitionV4** | **Program** name, **Canvas Size**, **Video Component** appearance, audio configuration |
| Workspace-wide audio **Preferences** | **WorkspacePreferencesV4** | One gain, one Mute and the mix membership per audio source, shared by all Programs and canvases |
| Per-**Program** canvas **Preferences** | **ProgramPreferences** | X/Y/Scale, layer visibility, and master volume |

**Preferences** never define a new **Video Component**. They refer to an existing **Video Component** by name.

## Video Layers

A **Video Layer** adds one **Video Component** to the **Program**'s **Video Track** and defines its order and placement. A **Video Component** may be used by more than one **Program**, with a different placement in each **Program**.

- **Layer order** is compositing order.
- A **Program** cannot contain the same **Video Component** more than once.
- Removing a **Video Layer** removes that component from the **Program** only; it does not delete the **Video Component**.
- Renaming or deleting a **Video Component** updates or removes its **Video Layer** references in **Preferences**.

### Coordinates, Scale, and Crop

**Video Layer** positions are stored in a coordinate system normalized by the canvas: X=0 is the left edge and X=1 the right edge, and Y=0 is the top edge and Y=1 the bottom edge. This normalization defines the coordinate system; it does not restrict the value. Any position is valid, including negative values and values beyond 1, which place the layer's origin outside the canvas. The compositor clips whatever falls outside, so a layer can be partly or entirely off the canvas.

The editor shows X and Y in pixels of the canvas being edited: **1920 × 1080** for Landscape and **1080 × 1920** for Portrait. X and Y accept integer pixels, including negative values and values beyond the canvas size. Decimal and fractional pixel input is rejected. Positions are stored as Rational32 values with the pixel count as numerator and an unreduced denominator of the canvas width for X or the canvas height for Y. Scale fields accept decimal input and store its digits as the numerator with a power-of-ten denominator, without reduction. Fractions and values that exceed Rational32 limits are rejected while preserving the draft. Display may omit trailing zeros.

Because positions are normalized, the same saved value keeps its relative place if the canvas resolution changes. For example, X=0.5 and Y=0.5 remain the center of the canvas. This coordinate contract applies to every layer type that supports placement, including **VFX Source**, **Clock**, and **Dynamic Text**.

Scale multiplies the layer's base size; a **VFX Source** at Scale 1 fills the canvas width and height. Width and height are intentionally not independent layer settings. **VFX Source**, **Clock**, and **Dynamic Text** layers support X, Y, and Scale. Full-canvas components such as fills, gradients, and test patterns do not expose placement controls.

**VFX Source** layers can also be cropped. Crop Top, Right, Bottom, and Left are percentages of the source content from 0 to 100, stored as Rational32 fractions of the content in [0, 1]. Cropping removes that part of the image and shrinks the layer by the same fraction; X and Y then place the top-left corner of the cropped image. Other layer kinds ignore crop values and do not show crop controls. Crop, position, and scale are separate per canvas, so Landscape and Portrait can show different parts of the same source.

## Video Components

**Video Components** hold reusable appearance and source configuration. They are configured from the **Workspace** sidebar, rather than from a **Program**'s **Video Layers** list. A **Program**'s layer resolves the component definition and then applies that **Program**'s placement preference.

This separation means that changing a component's appearance updates every **Program** which contains a layer for it, while moving or scaling a layer affects only that **Program**.

## Persistence and External Conversion

**Video Track** placement is stored in `ProgramPreferences.videoLayersByProgramName`, not in the **Program Definition** or **Video Component Definition**. Other **Output Track** types may use settings that are appropriate to their own semantics; **Video Layer** placement is not a generic **Output Track**-settings abstraction.

Workspace v4 is the target persistence format. Its package contract and CLI
workflow are described in [Workspace v4](../../../../Packages/LDTXCorelibs/Sources/LDTXCorelibs/docs/workspace-v4.md); the application
runtime uses the same v4 package model.

## Saving and Output

**Program Definition** edits are saved as part of the **Workspace**. Changes to **Preferences** are persisted with the **Workspace**. Starting **Output** saves the current **Workspace** and creates the runtime configuration from the selected **Program** plus its resolved **Output Tracks**, including **Video Layers**.

Every newly created Workspace stores concrete local-recording and YouTube-streaming
enablement values in its Output Destination. There is no application-wide default
for these flags. A missing persisted Output Destination is a legacy or malformed-data
recovery case; its fallback behavior is not a compatibility contract.

Selecting an existing YouTube broadcast is intentionally limited to the current
Workspace window session. LDTX does not persist the broadcast ID in the Workspace or
application preferences because a later session could otherwise reconnect to a stale
or unintended broadcast. The user selects again, or the application recommends from
the broadcasts currently available.

The running **Output Session** uses that runtime configuration; editing is locked while **Output** is active. Returning to Edit mode restores the editable **Workspace** model.

## Terminology

- **Active Program:** The single **Program** currently selected by the application. Every **Output** uses it.
- **Audio Track:** An **Output Track** that contributes one or more audio sources to the **Program** mix. A **Program** can have multiple audio tracks.
- **Aux Track:** A future non-primary **Output Track** type, such as one for timecode or captions. `Aux` is the formal name, not an abbreviation expanded in the UI or documentation.
- **Monitor:** An audio observation surface that spies, with near-zero latency, on every audio device whose monitor setting is enabled. It is not an **Output** and does not necessarily depend on the **Active Program**.
- **Output:** A consumer of the **Active Program**'s final composition, such as recording or streaming.
- **Output Service:** The service that selects and places physical output destinations for an **Output**.
- **Output Track:** A **Program**-owned structure that defines how the **Program** uses **Workspace resources** and contributes directly to an **Output**.
- **Preferences:** Colocated persisted settings for per-**Program** arrangement and operation.
- **Preview:** A video observation surface that spies on the **Active Program**'s **Video Track**. It is not an **Output**.
- **Program Definition:** The **Program** structure inside `WorkspaceDefinitionV4`, including its **Output Track** topology.
- **Video Component:** A reusable visual resource whose appearance and source configuration are defined by the **Workspace**.
- **Video Layer:** An ordered reference to a **Video Component** in the **Video Track**, with per-**Program** X, Y, and Scale.
- **Video Track:** The exactly-one visual-composition **Output Track** in a **Program**. Its editor is **Video Layers**.
- **Workspace:** A saved `.ldtxworkspace` bundle containing reusable resources, **Programs**, and their **Preferences**.
- **Workspace Definition:** The persisted reusable-resource and **Program** structure in `WorkspaceDefinitionV4`.

Programs can be renamed or deleted from the Programs Inspector. Rename uses a
name draft and validates uniqueness across all Workspace resources. Delete
requires confirmation and removes that Program's Landscape and Portrait
preferences. Both operations are unavailable during output.
