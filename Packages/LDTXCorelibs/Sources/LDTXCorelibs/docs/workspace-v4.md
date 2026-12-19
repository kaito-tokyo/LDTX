<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Workspace v4

Workspace v4 persists three protobuf documents in each
`.ldtxworkspace` package: `definition.pb`, `preferences.pb`, and
`output_settings.pb`. Its `Info.plist`
contains `CFBundlePackageType` with the value `BNDL`, `LDTXWorkspaceVersion`
with the integer value `4`, and `LDTXWorkspaceBundleVersion` with the string
value `4.1`. `LDTXWorkspaceVersion` identifies the logical Workspace version;
`LDTXWorkspaceBundleVersion` is an extensibility field and does not imply a
compatibility rule. JSON mirrors are not part of the package format. The current
format does not define `Assets` or `Extensions` resources.
Imported Core ML models are stored at
`VisionModels/<model_internal_id>/<original basename>.{mlmodel|mlpackage}`.
`model_internal_id` identifies a model resource independently of its referencing
Vision. Zero means no assignment. Reader selects the first supported basename in
lexicographic order within each model directory. WorkspaceV4Bundle and StateService
hold `visionModels: [Int64: URL]`, including earlier models that Undo may restore.
The Writer stores only the models that a Scene Detector refers to, and the images
that an Image Video Component refers to, and removes the package's other model and
image directories, so a package does not grow with every model or image once chosen.

Choosing a new model allocates its ID immediately and records its source URL.
Reselecting the same current URL preserves the ID. A Document never keeps URLs
into its package, because the framework replaces the package while saving:
its Reader copies every read model into the Document's model cache outside the
package, and capturing a Snapshot copies chosen models there too.
`WorkspaceModelFiles.stage` performs these copies; a model ID always names the
same model, so the first copy for an ID and basename is reused, and later
changes to or removal of the chosen file do not affect it. A Snapshot therefore
references only cache copies. Writer copies native model files or package trees
from the Snapshot before writing protobuf documents, without assigning IDs or
modifying references. Saving preserves the source URLs in Document and
StateService. Inference uses the runtime copy's cached URL and matches the saved
model ID and Vision settings rather than requiring the editing source URL to
equal the runtime URL. Every model in `visionModels`, including retained
historical models, is written on each save. Clearing an assignment sets
`model_internal_id` to zero and retains past resources. Automatic pruning is not
part of saving.

Importing a model does not compile it or execute inference.

Images shown by Image Video Components are stored at
`Images/<image_internal_id>/<original basename>`, where the basename ends in
`png`, `jpg`, `jpeg`, `heic`, `heif`, `tif`, `tiff`, or `webp`, and must name a
regular file. Images follow the model rules above: WorkspaceV4Bundle and
StateService hold `images: [Int64: URL]`; an image ID is assigned when an image is
chosen, is never shared with a model ID, and always names the same image; Reader
selects the first supported basename in lexicographic order within each image
directory; Document caches copies outside the package; Writer copies every image,
including retained historical images. Clearing an Image sets `image_internal_id`
to zero and retains past images. Saving checks only the name and file type of an
image; decoding happens when a Program draws it.

`LDTXMessages/Messages` owns protobuf message types and attribute accessors.
`LDTXCorelibs/WorkspaceBundleFormat` owns WorkspaceV4Bundle, package reads, writes, and
`WorkspaceBundleValidatorV4`. The validator is the Read/Write content gate:
it returns all independent diagnostics with field paths, entity IDs and violation
codes, without correcting values. Reader and Writer reject invalid content with
`WorkspaceV4ValidationError`, which retains the diagnostic array and presents all
violations together. Invalid fractions stop dependent comparisons only; validation
continues for other fields and resources. Editing and Snapshot capture do not run
this gate.

Internal IDs follow the LdtxInternalId layout in `workspace_v4_types.proto`:
`(milliseconds << 15) | (sub << 1) | 1`. Every entity, model and image ID is
issued with sub number 1 under a millisecond part that no other ID in the
Workspace uses; `WorkspaceInternalIDGenerator` waits for the next millisecond
instead of reusing one. Packages written before sub numbers existed carry a
random sub number. `WorkspaceInternalIDNormalizerV4` therefore rewrites, on
every read and before validation, each defined ID (the `internal_id` of every
Audio Input Device, Video Component, Program and Vision, and every model and
image directory) to the ID with sub number 1 under its millisecond part, and
every reference to a defined ID, including preference map keys, with it. An ID
that already has sub number 1 is unchanged, so reading a current package
changes nothing. The read is rejected with `conflictingInternalID` when two
defined IDs share a millisecond part, or when a reference to no defined ID
equals a rewritten ID and would come to name that entity. The app does not
repair such packages: `ldtx workspace validate` lists every conflicting field
and ID, and the package is repaired by editing its protobuf documents with
format-level tools. `ldtx workspace create --json` normalizes the definition and
preferences it is given before writing, so it rejects conflicting IDs up front
instead of creating a package that cannot be read. Saving writes the rewritten
IDs, including model and image directories under their new names.

`makeWorkspaceBundleReader(at:)` independently reads
`LDTXWorkspaceVersion` from `Info.plist` and selects a Reader using that logical
Workspace version. It currently selects V4 for the integer value `4`. The
factory does not throw; `WorkspaceBundleReader` carries either a
version-specific Reader or a cause-free failure case. The selected
`WorkspaceBundleReaderV4` uses
`WorkspaceBundleValidatorV4` before decoding either protobuf document. The
validator requires `CFBundlePackageType` to be `BNDL`,
`LDTXWorkspaceVersion` to be integer `4`. The Reader ignores
`LDTXWorkspaceBundleVersion`, including unknown, missing, and non-string values.
New bundles are written with the string `4.1`. Bundle Version `4.1` marks
packages whose internal IDs follow the sub-number layout described above;
`4.0` packages predate it and may carry random sub numbers, which reading
rewrites as described above, so the Reader still does not branch on the value.
Later bundle-version changes are reserved for fundamental, incompatible changes
to the bundle format or to the meaning of its identifiers. Protobuf model
changes alone do not require a bundle-version change. Logical format validation and reference integrity checks
still apply.
The `.v4` case wraps `WorkspaceBundleReaderV4`, which is initialized with the
package URL and reads that package with `read()`. Create a Reader for each read operation; it does not
represent reusable Workspace state. Missing or unsupported packages are
reported as read errors rather than through a separate existence query.
`WorkspaceBundleWriterV4` supports both individual document writes and complete
WorkspaceV4Bundle writes. Its destination-independent initializer performs no
filesystem work; `write(_:to:)` validates the bundle and serializes all three
envelopes before creating metadata, placing models, and writing the documents.
It writes a complete package from the WorkspaceV4Bundle alone: it never reads
the destination, always writes `Info.plist`, all models, and all three
documents, writes `launcher.json` when the launcher has entries, and does not
carry over resources that the bundle does not hold.
WorkspaceDocument defines inline Reader and Writer wrappers that choose their
async execution behavior and delegate package I/O to Corelibs. WriterV4 has no
SwiftUI dependency or retroactive DocumentWriter conformance.

For individual document writes, WriterV4 can be initialized with a package URL. Its
failable initializer creates the package directory and writes `Info.plist`;
failure to create or write that metadata returns `nil`. Its
`write(definition:)` and `write(preferences:)` methods atomically write their
respective protobuf documents independently; neither replaces the package or
validates the other document. Destination URL accessors throw if the Writer has
no bound package URL. The Writer accepts UUID values
for document identifiers and writes their 16-byte RFC 9562 network byte order
representation into each protobuf envelope. Its `makeExternalID()` operation creates UUIDv7 values
for callers that need new document identifiers.
Individual writes remain available for CLI operations. DocumentWriter delegates
complete-bundle saves to WriterV4 at the framework-supplied destination, and the
framework replaces the package with the result.
Shared bundle values are defined by
`LDTXCorelibs/WorkspaceBundleFormat`; read and write operations propagate Foundation and
Protobuf errors. `WorkspaceLockService` belongs to Workspace runtime
coordination: the Runtime retains the package lock for the open-window lifetime,
while CLI commands hold it for the duration of an operation. The Reader and
Writer do not acquire locks.

The application selects the V4 runtime from this protobuf-only layout before
decoding either document. A package containing either legacy JSON mirror is
treated as a non-V4 package, including when its protobuf documents are also
present; it is not partially opened as V4.

Each document is wrapped in its corresponding envelope, which records its
UUIDv7 `external_id` and a `WorkspaceDefinitionV4` or `WorkspacePreferencesV4`
payload. The protobuf message comments are the normative format specification;
the rendered reference is [workspace.html](../../../../../docs/protos/workspace.html).

The CLI creates Workspace v4 packages from Swift Codable JSON when needed:

```sh
ldtx workspace create Unite-20260910.ldtxworkspace --json definition.json \
  --preferences-json preferences.json
```

Generate these inputs with `JSONEncoder` using the Corelibs message types.
This is not ProtoJSON: property names are Swift names, oneofs use synthesized
associated-value enum objects, enum values are integers, and integer-keyed maps
use Codable's array representation. Non-optional collection properties must be
present when decoding. Missing singular fields remain nil; explicit zero, false,
and empty values retain their presence. Application defaults are resolved by
consumers rather than supplied by message getters.

`ldtx workspace dump` prints the stored v4 Program layer references, and
`ldtx workspace validate` verifies that both persisted documents are valid v4
envelopes. The application opens v4 packages through the owning
`WorkspaceWindowRuntime`, directly from the v4 protobuf documents. It persists the
Workspace definition and mutable preferences directly through the two v4
envelopes.

## Launcher

The launcher is a list of links and applications the user opens while working
with a Workspace, such as YouTube Studio or a popped-out chat. It is not part of output, and
`definition.pb` and `preferences.pb` hold only what output uses, so the launcher
is stored outside the protobuf documents, as `launcher.json` in the package. It
does not affect the Workspace version: compatibility of this file is
deliberately loose.

The Launcher Bar, a row above the Content pane, shows one button per link and
opens it in the chosen application or the default browser. The bar also opens
all links at once and edits the list in a sheet; edits are Document edits with
Undo.

```json
{
  "entries" : [
    {
      "applicationBundleIdentifier" : "com.apple.Safari",
      "color" : "red",
      "name" : "YouTube Studio",
      "url" : "https://studio.youtube.com/"
    }
  ]
}
```

`WorkspaceLauncher` in `LDTXCorelibs/WorkspaceBundleFormat` is the
WorkspaceV4Bundle field and its codec. Decoding is permissive: unknown keys are
ignored, missing or mistyped fields take their defaults, entries that are not
objects are dropped, and a missing or unreadable file is an empty launcher, so
the launcher never prevents a Workspace from opening. An unreadable file is
replaced by the launcher in memory on the next save. The validator does not
check the launcher. The Writer omits the file when there are no entries.

Each entry has a name, a URL, an optional application bundle identifier and an
optional color.
Only absolute `http` and `https` URLs with a host can be opened. The
application is stored by bundle identifier rather than path, so the Workspace
keeps working on another Mac; when no application is named or the named one is
not installed, the URL opens in the default application. An entry with an empty
URL and an application opens only that application, such as a chat or
streaming companion app; with no URL there is no default to fall back to, so
an application that is not installed is reported as an error. An entry with
neither cannot be opened. The name is only what the user enters; it is never
derived from the application.

An entry may also name a button color from a fixed palette of system colors:
`red`, `orange`, `yellow`, `green`, `blue`, `purple`, `pink` or `gray`. The
palette keeps titles readable in light and dark appearance. A missing or
unknown color, such as one added by a later version, is the standard button
color.

The Launcher toolbar menu of the Workspace window lists the entries, opens all
of them with Open All, and edits them in a sheet. Edits commit to the Document
like other Workspace edits and take part in Undo. Opening goes through
`WorkspaceRuntimeActions.openLauncherEntry(_:)`, implemented by the
Coordinator with `NSWorkspace`, and reports a failure to the Workspace error
alert. Opening and editing stay available during output.

## Audio devices, VFX Sources, and OCR

The Workspace model stores audio inputs in `audio_devices`. Video inputs are
VFX Source Video Components; physical camera assignments are app-local and keyed
by the VFX Source internal ID. Sources may remain unassigned. Multiple Sources
can share a camera while applying their own effects. Programs reference only
Video Components, and the optional PTS master references a VFX Source.

OCR Visions reference `video_component_internal_id` and analyze the component
after effects, before Program cropping, placement, visibility, and compositing.
Only VFX Source components are supported as OCR inputs, using their input
resolution. Clock, Dynamic Text, and other generated components are rejected
with `unsupportedVisionInput`. The ROI is applied to the VFX Source image.
OCR does not require a selected Program or active output.
A referenced component cannot be deleted until its Program, OCR, and PTS
references are removed.

No migration or compatibility adapter is provided for removed model fields.
The bundle-version value is not a compatibility gate.
Removed protobuf fields are reserved, and their numbers are not reused.

On macOS 27, Fast recognition with language correction disabled uses Accurate
recognition to avoid a reproduced TextRecognition framework crash. The saved
recognition preferences remain unchanged, and the Inspector displays this
behavior. Recognition results and failures appear in the OCR Inspector.
