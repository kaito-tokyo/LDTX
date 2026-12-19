// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

struct VfxVideoComponentInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let internalID: Int64
  let deviceRegistry: any WorkspaceDeviceRegistry
  let appletData: WorkspaceAppletData

  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  var body: some View {
    Form {
      VideoComponentProgramLayers(
        stateService: stateService, appletData: appletData, componentID: internalID)
      formContent
      WorkspaceResourceDeleteButton(
        stateService: stateService, kind: .videoComponent, id: internalID)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    Section("VFX Source") {
      if let component {
        TextField("Name", text: nameBinding)
          .disabled(stateService.isOutputActive)
        WorkspacePhysicalDeviceField(
          title: "Physical Device", internalID: internalID, isAudio: false,
          stateService: stateService, appletData: appletData, deviceRegistry: deviceRegistry,
          runtimeActions: runtimeActions)
        Toggle("Background Removal", isOn: backgroundRemovalBinding)
          .disabled(stateService.isOutputActive)
        Picker("Model", selection: backgroundRemovalModelBinding) {
          Text("MediaPipe Landscape").tag(
            Ldtx_Workspace_V4_BackgroundRemovalVfxEffect.Model.mediapipeLandscape)
          Text("Unspecified").tag(Ldtx_Workspace_V4_BackgroundRemovalVfxEffect.Model.unspecified)
        }
        .disabled(stateService.isOutputActive || !hasBackgroundRemoval)
        Text("Effects: \(component.effects.count)")
          .foregroundStyle(.secondary)
      } else {
        Text("This item is no longer present in the Workspace.")
          .foregroundStyle(.secondary)
      }
    }

  }

  private var component: Ldtx_Workspace_V4_VfxSourceComponent? {
    stateService.videoComponent(internalID)
  }

  private var nameBinding: Binding<String> {
    stateService.videoComponentBinding(
      internalID, \Ldtx_Workspace_V4_VfxSourceComponent.displayName, fallback: nil,
      undoManager: undoManager
    ).defaulting(to: "")
  }

  private var hasBackgroundRemoval: Bool {
    component?.effects.contains(where: {
      if case .backgroundRemoval = $0.videoEffect { true } else { false }
    }) ?? false
  }

  private var backgroundRemovalBinding: Binding<Bool> {
    Binding(
      get: { hasBackgroundRemoval },
      set: { enabled in
        edit { value in
          value.effects.removeAll {
            if case .backgroundRemoval = $0.videoEffect { true } else { false }
          }
          if enabled {
            var effect = Ldtx_Workspace_V4_BackgroundRemovalVfxEffect()
            effect.model = .mediapipeLandscape
            var effectWrapper = Ldtx_Workspace_V4_VideoEffectWrapper()
            effectWrapper.videoEffect = .backgroundRemoval(effect)
            value.effects.append(effectWrapper)
          }
        }
      }
    )
  }

  private var backgroundRemovalModelBinding:
    Binding<Ldtx_Workspace_V4_BackgroundRemovalVfxEffect.Model>
  {
    Binding(
      get: {
        component?.effects.compactMap {
          wrapper -> Ldtx_Workspace_V4_BackgroundRemovalVfxEffect.Model? in
          guard case .backgroundRemoval(let value) = wrapper.videoEffect else { return nil }
          return value.model
        }.first ?? .mediapipeLandscape
      },
      set: { model in
        edit { value in
          guard
            let index = value.effects.firstIndex(where: {
              if case .backgroundRemoval = $0.videoEffect { true } else { false }
            }),
            case .backgroundRemoval(var effect) = value.effects[index].videoEffect
          else { return }
          effect.model = model
          value.effects[index].videoEffect = .backgroundRemoval(effect)
        }
      }
    )
  }
  /// Applies `mutation` to this VFX source as one Undo step.
  private func edit(_ mutation: (inout Ldtx_Workspace_V4_VfxSourceComponent) -> Void) {
    stateService.editVideoComponent(internalID, undoManager: undoManager, mutation)
  }

}
