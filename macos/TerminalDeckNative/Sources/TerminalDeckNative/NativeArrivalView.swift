import SwiftUI
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The real first section of Settings > Cloud. No account, provider, disk or network owner is created here.
struct NativeArrivalView: View {
  var store: NativeArrivalStore = .shared
  @Environment(\.deckSettingsOpen) private var openSettings
  @State private var signInTask: Task<Void, Never>?

  var body: some View {
    if store.attached {
      VStack(alignment: .leading, spacing: DeckTokens.Spacing.s8) {
        HStack(spacing: DeckTokens.Spacing.s8) {
          if store.selectedKind != nil {
            Button { store.select(kind: nil) } label: {
              Label(NativeArrivalWords.title, systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NativeArrivalWords.title)
          } else {
            Text(NativeArrivalWords.title).font(DeckSettingsLook.groupTitle)
          }
          DeckSettingsInfoButton(label: NativeArrivalWords.title, text: NativeArrivalWords.info)
          Spacer(minLength: DeckTokens.Spacing.s8)
          // C19: one device directory. This opens its existing Profile owner, never a second tab/list.
          Button(NativeArrivalWords.everywhere) { openSettings(NativeCloudSettings.devicesListID) }
            .buttonStyle(.plain)
            .foregroundStyle(DeckTokens.accent)
        }
        .lineLimit(1)
        .padding(.horizontal, DeckSettingsLook.rowPadding)

        VStack(alignment: .leading, spacing: 0) {
          if let model = store.model {
            NativeArrivalProgressLine(model: model)
              .padding(DeckSettingsLook.rowPadding)
            rows(model)
            if store.selectedKind == nil || store.selectedKind == "code" {
              localCode(model)
            }
            ForEach(store.signIns) { signIn in
              HStack(spacing: DeckTokens.Spacing.s8) {
                Text("Sign in to \(signIn.name) on this Mac").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: DeckTokens.Spacing.s8)
                Button("Sign in") {
                  signInTask?.cancel()
                  signInTask = Task { await store.signIn(signIn) }
                }
                .accessibilityLabel("Sign in to \(signIn.name)")
                .disabled(store.acting)
              }
              .padding(.horizontal, DeckSettingsLook.rowPadding)
              .frame(minHeight: DeckSettingsLook.rowHeight)
            }
          } else if store.problem == nil {
            Text("Checking").foregroundStyle(DeckTokens.textSecondary)
              .padding(DeckSettingsLook.rowPadding)
          }
          if let problem = store.problem {
            HStack(spacing: DeckTokens.Spacing.s8) {
              Text(problem).lineLimit(1)
              Spacer(minLength: DeckTokens.Spacing.s8)
              Button("Try again") {
                signInTask?.cancel()
                signInTask = Task { await store.refresh() }
              }
              .disabled(store.page.isReading || store.acting)
            }
            .padding(DeckSettingsLook.rowPadding)
          }
        }
        .font(DeckTokens.Typography.body)
        .background(DeckSettingsLook.groupFill, in: RoundedRectangle(cornerRadius: DeckSettingsLook.groupRadius))
      }
      .task(id: store.bindingRevision) { await store.refresh() }
      .onChange(of: store.bindingRevision) { _, _ in
        signInTask?.cancel()
        signInTask = nil
      }
      .onDisappear {
        signInTask?.cancel()
        signInTask = nil
      }
    }
  }

  @ViewBuilder private func localCode(_ model: CloudArrivalProgress.Model) -> some View {
    if let facts = store.localCode, !facts.isEmpty {
      DisclosureGroup {
        ForEach(facts, id: \.key) { fact in
          NativeArrivalCodeDetail(name: NativeArrivalWords.codeProject(fact, model: model),
            status: NativeArrivalWords.code(fact))
        }
      } label: {
        Text("Local code details")
          .font(DeckTokens.Typography.callout)
          .foregroundStyle(DeckTokens.textSecondary)
      }
      .help(NativeArrivalWords.localCodeInfo)
      .padding(DeckSettingsLook.rowPadding)
    } else if let problem = store.localCodeProblem {
      Text(problem)
        .font(DeckTokens.Typography.callout)
        .foregroundStyle(DeckTokens.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(DeckSettingsLook.rowPadding)
    }
  }

  @ViewBuilder private func rows(_ model: CloudArrivalProgress.Model) -> some View {
    if let kind = store.selectedKind {
      Text(model.kinds.first { $0.key == kind }?.title ?? "Projects")
        .font(DeckSettingsLook.groupTitle)
        .padding(.horizontal, DeckSettingsLook.rowPadding)
        .frame(minHeight: DeckSettingsLook.rowHeight, alignment: .leading)
      // These are the same reducer leaves as the kind row, including account-wide records.
      if let projects = try? store.projects() {
        ForEach(projects, id: \.key) { row in
          NativeArrivalRow(row: row)
        }
      } else {
        Text("Could not read project progress").padding(DeckSettingsLook.rowPadding)
      }
    } else {
      ForEach(model.kinds, id: \.key) { row in
        Button { store.select(kind: row.key) } label: {
          NativeArrivalRow(row: row, disclosure: true)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.title)
        .accessibilityValue(NativeArrivalWords.details(row))
      }
    }
  }
}

/// The detail wraps at narrow widths; it cannot force signed counters off the page.
struct NativeArrivalCodeDetail: View {
  let name: String
  let status: String

  var body: some View {
    VStack(alignment: .leading, spacing: DeckTokens.Spacing.s4) {
      Text(name).font(DeckTokens.Typography.body)
      Text("Repository · " + status)
        .font(DeckTokens.Typography.callout)
        .foregroundStyle(DeckTokens.textSecondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, minHeight: DeckSettingsLook.rowHeight, alignment: .leading)
    .padding(.vertical, DeckTokens.Spacing.s4)
    .accessibilityElement(children: .combine)
  }
}

/// No separators, second lines or hover geometry. Long names yield to the unchanged numbers and state.
struct NativeArrivalRow: View {
  let row: CloudArrivalProgress.Row
  var disclosure = false

  var body: some View {
    HStack(spacing: DeckTokens.Spacing.s8) {
      Text(row.title).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
      Text(NativeArrivalWords.counts(row.counts))
        .font(DeckTokens.Typography.caption)
        .foregroundStyle(DeckTokens.textSecondary)
        .monospacedDigit().fixedSize()
      Text(NativeArrivalWords.status(row))
        .font(DeckTokens.Typography.callout)
        .foregroundStyle(DeckTokens.textSecondary)
        .fixedSize()
      if disclosure {
        Image(systemName: "chevron.right").font(DeckTokens.Typography.micro)
          .foregroundStyle(DeckTokens.textTertiary).accessibilityHidden(true)
      }
    }
    .padding(.horizontal, DeckSettingsLook.rowPadding)
    .frame(maxWidth: .infinity, minHeight: DeckSettingsLook.rowHeight, alignment: .leading)
    .help(NativeArrivalWords.details(row))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(row.title)
    .accessibilityValue(NativeArrivalWords.details(row))
  }
}

/// C19's injectable status for the existing Profile device row/detail; no device-management actions here.
struct NativeArrivalDeviceProgress: View {
  let device: CloudArrivalProgress.Device
  var body: some View {
    Text(NativeArrivalWords.device(device))
      .font(DeckTokens.Typography.callout)
      .foregroundStyle(DeckTokens.textSecondary)
      .lineLimit(1)
      .help(NativeArrivalDeviceInfo.text(device))
  }
}

private enum NativeArrivalDeviceInfo {
  static func text(_ device: CloudArrivalProgress.Device) -> String {
    let at = device.service.presence?.observedAt ?? device.service.lastReportAt
    guard at > 0 else { return "Not seen yet" }
    let date = Date(timeIntervalSince1970: Double(at) / 1000).formatted(date: .abbreviated, time: .shortened)
    return "Last seen \(date)" + (device.service.presence?.stale == true ? " · Offline" : "")
  }
}
