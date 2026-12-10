import AVFoundation
import AppKit
import ApplicationServices
import Speech
import SwiftUI

/// Settings share the companion's attached surface and the full-window host.
/// Provider saves continue through AppModel's existing Keychain-backed path.
@MainActor struct CompanionSettingsView: View {
  @ObservedObject var model: AppModel
  var openDestination: ((String) -> Void)? = nil
  @State private var selection = CompanionSettingsPage.general
  @State private var shortcuts = ShortcutPreferences.load()
  @State private var cursorPreferences = CursorCompanionPreferences.load()
  @State private var feedback: String?
  @State private var feedbackIsError = false
  @State private var permissions = CompanionPermissionSnapshot.current()
  @AppStorage(VoiceRecognitionLanguage.preferenceKey)
  private var speechLocale = VoiceRecognitionLanguage.defaultIdentifier
  @AppStorage("earlyVoiceGuidance") private var earlyVoiceGuidance = false
  @State private var recognitionLocales: [Locale]?

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          VStack(alignment: .leading, spacing: 7) {
            Text(selection.rawValue)
              .font(.system(size: 23, weight: .semibold, design: .rounded))
              .accessibilityAddTraits(.isHeader)
            Text(selection.detail)
              .font(.system(size: 12, design: .rounded))
              .foregroundStyle(SettingsColors.secondary)
          }
          pageContent
          if let feedback {
            Label(
              feedback, systemImage: feedbackIsError ? "exclamationmark.circle" : "checkmark.circle"
            )
            .font(.system(size: 12, design: .rounded))
            .foregroundStyle(feedbackIsError ? Color.orange : SettingsColors.secondary)
            .textSelection(.enabled)
            .accessibilityIdentifier("companion.settings.feedback")
          }
        }
        .frame(maxWidth: 650, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(26)
      }
      .id(selection)
      .scrollIndicators(.automatic)
      .accessibilityIdentifier("companion.settings.content")
    }
    .font(.system(size: 13, design: .rounded))
    .foregroundStyle(SettingsColors.text)
    .background(SettingsColors.background)
    .tint(SettingsColors.accent)
    .preferredColorScheme(.dark)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      permissions = .current()
    }
    .onReceive(NotificationCenter.default.publisher(for: .shortcutPreferencesDidChange)) { _ in
      shortcuts = .load()
    }
    .onReceive(NotificationCenter.default.publisher(for: .cursorCompanionPreferencesDidChange)) {
      _ in
      cursorPreferences = .load()
    }
    .onChange(of: cursorPreferences) { _, preferences in preferences.save() }
  }

  private func showPage(_ page: CompanionSettingsPage) {
    selection = page
    feedback = nil
    permissions = .current()
  }

  private var accessLink: some View {
    Button {
      showPage(.privacy)
    } label: {
      Label("Review macOS permissions", systemImage: "hand.raised")
    }
    .accessibilityIdentifier("companion.settings.reviewPermissions")
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text("Preferences")
        .font(.system(size: 11, weight: .medium, design: .rounded))
        .foregroundStyle(SettingsColors.secondary)
        .padding(.horizontal, 12).padding(.bottom, 10)
      ForEach(CompanionSettingsPage.allCases) { page in
        if page == .providers || page == .privacy {
          Divider().overlay(.white.opacity(0.04)).padding(.vertical, 9)
        }
        Button {
          showPage(page)
        } label: {
          HStack(spacing: 10) {
            Image(systemName: page.symbol).font(.system(size: 13)).frame(width: 17)
              .foregroundStyle(selection == page ? SettingsColors.text : SettingsColors.secondary)
            Text(page.rawValue).font(
              .system(
                size: 12, weight: selection == page ? .semibold : .regular,
                design: .rounded))
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 12).padding(.vertical, 10)
          .background(
            selection == page ? Color.white.opacity(0.09) : .clear,
            in: RoundedRectangle(cornerRadius: 9)
          )
          .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("companion.settings.page.\(page.id)")
        .accessibilityAddTraits(selection == page ? .isSelected : [])
      }
      Spacer(minLength: 22)
      VStack(alignment: .leading, spacing: 4) {
        Text("OpenCompanion").foregroundStyle(SettingsColors.text.opacity(0.8))
        Text(versionDescription).foregroundStyle(SettingsColors.secondary)
      }
      .font(.system(size: 10, design: .rounded))
      .padding(.horizontal, 12).padding(.bottom, 4)
    }
    .padding(.horizontal, 12).padding(.vertical, 24)
    .frame(width: 180, alignment: .leading)
    .background(SettingsColors.sidebar)
  }

  @ViewBuilder private var pageContent: some View {
    switch selection {
    case .general: general
    case .voice: voice
    case .cursor: cursor
    case .shortcuts: shortcutSettings
    case .providers: providers
    case .connections: connections
    case .privacy: privacy
    }
  }

  private var general: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("Companion") {
        Toggle("Suggest next steps", isOn: Binding(
          get: { model.nextStepPreferences.enabled },
          set: { enabled in model.setNextStepsEnabled(enabled) }))
          .accessibilityIdentifier("companion.settings.suggestNextSteps")
        rowDivider
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text("At home in your notch").fontWeight(.medium)
            detail("Open a conversation without leaving the app you are using.")
          }
          Spacer(minLength: 12)
          Button("Show companion", action: model.showBadge)
            .accessibilityIdentifier("companion.settings.showCompanion")
        }
        rowDivider
        HStack {
          Text("Current activity")
          Spacer()
          Text(model.automaticTaskStatus ?? model.state)
            .foregroundStyle(SettingsColors.secondary)
            .multilineTextAlignment(.trailing)
        }
      }
      settingsGroup("Ask naturally") {
        instruction(
          "Hold Control + Option",
          detail: "Ask a question, ask how to do something, or ask me to do it for you. An app can open while you speak.",
          symbol: "waveform")
        detail(
          "For screen tasks, your provider may receive screenshots and visible controls as the task progresses. Stop ends the task without undoing completed steps."
        )
        accessLink
      }
      settingsGroup("Screen context") {
        Text("Capture display").fontWeight(.medium)
        Picker(
          "Capture display",
          selection: Binding(
            get: { model.selectedDisplay ?? 0 },
            set: { model.selectedDisplay = $0 == 0 ? nil : $0 }
          )
        ) {
          Text("First available display").tag(UInt32(0))
          ForEach(NSScreen.screens, id: \.self) { screen in
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
              as? NSNumber
            {
              Text(screen.localizedName).tag(number.uint32Value)
            }
          }
        }
        .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("companion.settings.captureDisplay")
        detail(
          "Add screen chooses a frame from this display for your next question. You can also select a window or region from the conversation."
        )
      }
      settingsGroup("About") {
        HStack {
          Text("OpenCompanion")
          Spacer()
          Text(versionDescription).foregroundStyle(SettingsColors.secondary)
        }
        detail("An independent, open-source companion for your Mac.")
        Link(
          "Source and feature status",
          destination: URL(string: "https://github.com/Nithesh8678/opencompanion")!)
      }
    }
  }

  private var voice: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("Spoken answers") {
        Toggle(isOn: $model.configuration.speechEnabled) {
          VStack(alignment: .leading, spacing: 5) {
            Text("Read answers aloud").fontWeight(.medium)
            detail("Applies to typed questions. Spoken questions can also receive spoken answers.")
          }
        }
        .toggleStyle(.switch).controlSize(.small)
        .accessibilityIdentifier("companion.settings.readAloud")
        HStack {
          Button("Save voice preference") {
            model.configuration.save()
            feedbackIsError = false
            feedback = "Voice preference saved."
          }
          Spacer()
          Button("Stop response", action: model.stop)
            .disabled(
              !model.busy && !model.listening && !model.presentingExplanation
                && model.state != "Speaking" && model.automaticTaskStatus == nil)
        }
      }
      settingsGroup("Speech recognition") {
        if let recognitionLocales { languagePicker(recognitionLocales) }
        detail(
          "Changes apply to your next recording. Apple Speech runs on this Mac when available. Otherwise Apple may process audio."
        )
      }
      .onAppear {
        recognitionLocales = SFSpeechRecognizer.supportedLocales().sorted {
          VoiceRecognitionLanguage.name($0).localizedStandardCompare(
            VoiceRecognitionLanguage.name($1)) == .orderedAscending
        }
      }
      settingsGroup("Talk your way") {
        instruction(
          "Hold Control + Option",
          detail: "Ask a question, request a walkthrough or describe the task you want done. Release either key when finished.",
          symbol: "waveform")
        rowDivider
        instruction(
          "Talk button",
          detail: "Record a transcript, review it in the composer, then send when ready.",
          symbol: "mic")
        rowDivider
        instruction("Escape", detail: "Stop the current recording, response or task.", symbol: "escape")
        Label(
          model.voiceShortcutStatus,
          systemImage: model.voiceShortcutAvailable ? "checkmark.circle" : "info.circle"
        )
        .font(.system(size: 11, design: .rounded)).foregroundStyle(SettingsColors.secondary)
        .textSelection(.enabled)
      }
    }
  }

  private var cursor: some View {
    settingsGroup("Beside your pointer") {
      Toggle(isOn: $cursorPreferences.enabled) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Floating cursor").fontWeight(.medium)
          detail("The companion leaves the notch when you ask. Clear tucks it away again.")
        }
      }
      .toggleStyle(.switch).controlSize(.small)
      .accessibilityIdentifier("companion.settings.cursor.enabled")
      rowDivider
      Toggle(isOn: $cursorPreferences.showReplies) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Replies beside cursor").fontWeight(.medium)
          detail("See short answers as they appear. Full answers stay in Chat.")
        }
      }
      .toggleStyle(.switch).controlSize(.small)
      .disabled(!cursorPreferences.enabled)
      .accessibilityIdentifier("companion.settings.cursor.showReplies")
      rowDivider
      Toggle(isOn: $cursorPreferences.screenGuidanceEnabled) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Allow automatic screen context").fontWeight(.medium)
          detail(
            "For guidance and tasks, OpenCompanion can share fresh screenshots and visible controls with your provider to check each step. Use Stop to end a task."
          )
        }
      }
      .toggleStyle(.switch).controlSize(.small)
      .accessibilityIdentifier("companion.settings.cursor.screenGuidance")
      if let activity = model.automaticTaskStatus ?? model.activeGuidanceStatus {
        detail(activity)
      }
      if let timing = model.lastVoiceMarkTiming { detail(timing) }
      rowDivider
      Toggle(isOn: $earlyVoiceGuidance) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Analyze while I speak").fontWeight(.medium)
          detail(
            "To prepare a response sooner, OpenCompanion may send a screenshot and partial speech to your provider during Control + Option. Canceling cannot recall data already sent."
          )
        }
      }
      .toggleStyle(.switch).controlSize(.small)
      .disabled(!cursorPreferences.screenGuidanceEnabled)
      .accessibilityIdentifier("companion.settings.cursor.earlyVoiceGuidance")
      .onChange(of: earlyVoiceGuidance) { _, enabled in
        if !enabled { model.revokeEarlyVoice() }
      }
      accessLink
    }
  }

  private var shortcutSettings: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("Voice shortcut") {
        Toggle("Hold Control + Option to talk", isOn: $shortcuts.voiceHoldEnabled)
          .toggleStyle(.switch).controlSize(.small)
          .accessibilityIdentifier("settings.shortcuts.voiceHold")
        detail(
          "Release either modifier to finish. Another key, Command, Shift or Fn cancels the hold. If this conflicts with VoiceOver, turn it off here."
        )
        if earlyVoiceGuidance && cursorPreferences.screenGuidanceEnabled {
          detail(
            "Your provider may receive a screenshot and partial speech before release. Change Analyze while I speak in Cursor."
          )
        }
        Label(
          model.voiceShortcutStatus,
          systemImage: model.voiceShortcutAvailable ? "checkmark.circle" : "keyboard"
        )
        .font(.system(size: 11, design: .rounded)).foregroundStyle(SettingsColors.secondary)
        .textSelection(.enabled)
        HStack {
          Button("Allow global shortcut…") {
            _ = VoiceShortcutMonitor.requestListenPermission()
            permissions = .current()
          }
          Button("Input Monitoring settings") { openPrivacy("Privacy_ListenEvent") }
        }
      }
      settingsGroup("Keyboard shortcuts") {
        shortcutEditor("Open companion for text", shortcut: $shortcuts.openShortcut)
        rowDivider
        Toggle("Enable a screen capture shortcut", isOn: $shortcuts.captureEnabled)
          .toggleStyle(.switch).controlSize(.small)
        if shortcuts.captureEnabled {
          shortcutEditor("Capture selected display", shortcut: $shortcuts.captureShortcut)
          detail("Adds one screen frame to your next question.")
        }
      }
      HStack {
        Button("Save shortcuts", action: saveShortcuts)
          .buttonStyle(.borderedProminent).accessibilityIdentifier(
            "companion.settings.saveShortcuts")
        Button("Reset defaults") {
          shortcuts = .defaults
          feedbackIsError = false
          feedback = "Defaults selected. Save shortcuts to apply them."
        }
      }
      detail(
        "If a shortcut is already in use, the last working shortcut remains available for this session. The companion reports registration conflicts."
      )
    }
  }

  private var providers: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("Connection") {
        Picker("Reasoning provider", selection: $model.providerMode) {
          Text("ChatGPT via Codex").tag("ChatGPT via Codex")
          Text("API key or self-hosted").tag("API key or self-hosted")
        }
        .pickerStyle(.menu).accessibilityIdentifier("companion.settings.providerMode")
        rowDivider
        if model.providerMode == "ChatGPT via Codex" {
          settingsField("Codex executable") {
            TextField("Path to Codex", text: $model.codexPath)
              .accessibilityIdentifier("companion.settings.codexPath")
          }
          settingsField("Conversation model") {
            TextField("Use Codex default", text: $model.codexModel)
              .accessibilityIdentifier("companion.settings.codexModel")
          }
          settingsField("Screen guidance") {
            Picker("Screen guidance model", selection: $model.guidanceModelPreference) {
              Text("Terra").tag(GuidanceModelPreference.terra)
              Text("Conversation model").tag(GuidanceModelPreference.conversation)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("companion.settings.guidanceModel")
          }
          detail(
            "Terra handles screen analysis and highlighting. With no conversation model entered, visual lessons also prefer available Terra; chat uses the account default. An entered model applies to chat and visual lessons. Visual lessons request a supported fast effort."
          )
          Text(model.guidanceProviderStatus)
            .font(.system(size: 12, design: .rounded))
            .foregroundStyle(SettingsColors.secondary)
            .accessibilityIdentifier("companion.settings.guidanceModelStatus")
          detail(
            "Uses your installed Codex CLI and its ChatGPT sign-in. Run codex login in Terminal to sign in. OpenCompanion does not read or copy login tokens."
          )
        } else {
          settingsField("API base URL") {
            TextField("https://api.openai.com/v1", text: $model.configuration.endpoint)
              .accessibilityIdentifier("companion.settings.apiEndpoint")
          }
          settingsField("Model ID") {
            TextField("Provider model ID", text: $model.configuration.model)
              .accessibilityIdentifier("companion.settings.apiModel")
          }
          settingsField("API key or relay token") {
            SecureField("Stored in macOS Keychain", text: $model.apiKey)
              .accessibilityIdentifier("companion.settings.apiCredential")
          }
          detail(
            "Use an HTTPS endpoint, or HTTP on localhost for a local server. API access is separate from a ChatGPT plan. Saving an empty key removes the credential for this endpoint."
          )
        }
      }
      HStack {
        Button("Save settings", action: saveProviderSettings)
          .buttonStyle(.borderedProminent).accessibilityIdentifier(
            "companion.settings.saveProvider")
        Button("Test live connection", action: model.testConnection)
          .disabled(model.connectionStatus == "Testing a live request…")
          .accessibilityIdentifier("companion.settings.testProvider")
      }
      Text(model.connectionStatus)
        .font(.system(size: 12, design: .rounded)).foregroundStyle(SettingsColors.secondary)
        .textSelection(.enabled).accessibilityIdentifier("companion.settings.connectionStatus")
      detail("The connection test sends a short request to your selected provider.")
    }
  }

  private var connections: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("Browser") {
        CompanionBrowserSettings(browser: model.browser)
      }
      settingsGroup("Tools and desktop") {
        instruction(
          "Connect your tools",
          detail:
            "Configure an MCP server, discover its actual tools, and review arguments before calling one.",
          symbol: "point.3.connected.trianglepath.dotted")
        rowDivider
        instruction(
          "Desktop actions",
          detail:
            "Inspect an app's current targets before explicitly activating or acting on them.",
          symbol: "macwindow")
        Button("Open connection tools") { openWorkspace("Connections") }
          .accessibilityIdentifier("companion.settings.openConnections")
      }
    }
  }

  private var privacy: some View {
    VStack(alignment: .leading, spacing: 18) {
      settingsGroup("macOS permissions") {
        permissionRow(
          "Microphone", status: permissions.microphone, granted: permissions.microphoneAllowed,
          explanation: "Used when you start voice input.",
          buttonTitle: permissions.canRequestMicrophone ? "Request…" : "Settings…"
        ) {
          if permissions.canRequestMicrophone {
            Task {
              _ = await AVCaptureDevice.requestAccess(for: .audio)
              permissions = .current()
            }
          } else {
            openPrivacy("Privacy_Microphone")
          }
        }
        rowDivider
        permissionRow(
          "Speech Recognition", status: permissions.speech, granted: permissions.speechAllowed,
          explanation: "Turns your speech into a transcript.",
          buttonTitle: permissions.canRequestSpeech ? "Request…" : "Settings…"
        ) {
          if permissions.canRequestSpeech {
            Task {
              _ = await VoiceService.speechAuthorization()
              permissions = .current()
            }
          } else {
            openPrivacy("Privacy_SpeechRecognition")
          }
        }
        rowDivider
        permissionRow(
          "Screen Recording", status: permissions.screen ? "Allowed" : "Needs permission",
          granted: permissions.screen,
          explanation: "Captures screens for guidance, tasks and manually added context. Analyze while I speak can share a screenshot with your provider before release.",
          buttonTitle: permissions.screen ? "Settings…" : "Request…"
        ) {
          if permissions.screen {
            openPrivacy("Privacy_ScreenCapture")
          } else {
            _ = CGRequestScreenCaptureAccess()
            permissions = .current()
          }
        }
        if !permissions.screen {
          detail(
            "If macOS already shows access enabled, quit and reopen OpenCompanion, then refresh the status."
          )
          Button("Screen Recording settings") { openPrivacy("Privacy_ScreenCapture") }
        }
        rowDivider
        permissionRow(
          "Accessibility", status: permissions.accessibility ? "Allowed" : "Needed for app control",
          granted: permissions.accessibility,
          explanation: "Reads visible controls and lets OpenCompanion click or type when you ask it to perform a task.",
          buttonTitle: permissions.accessibility ? "Settings…" : "Request…"
        ) {
          if permissions.accessibility {
            openPrivacy("Privacy_Accessibility")
          } else {
            AccessibilityService.requestPermission()
            permissions = .current()
          }
        }
        if !permissions.accessibility {
          Button("Accessibility settings") { openPrivacy("Privacy_Accessibility") }
        }
        rowDivider
        permissionRow(
          "Input Monitoring", status: permissions.input ? "Allowed" : "Needs permission",
          granted: permissions.input, explanation: "Enables the global hold-to-talk shortcut.",
          buttonTitle: permissions.input ? "Settings…" : "Request…"
        ) {
          if permissions.input {
            openPrivacy("Privacy_ListenEvent")
          } else {
            _ = VoiceShortcutMonitor.requestListenPermission()
            permissions = .current()
          }
        }
        if !permissions.input {
          Button("Input Monitoring settings") { openPrivacy("Privacy_ListenEvent") }
        }
        Button("Refresh permission status") { permissions = .current() }
        detail(
          "Text and notebooks remain available when permissions are denied. macOS may ask you to restart after changing access."
        )
      }
      settingsGroup("Memory and local data") {
        HStack {
          Text("Saved memories")
          Spacer()
          Text("\(model.records.filter { $0.kind == "memory" }.count)")
            .foregroundStyle(SettingsColors.secondary)
        }
        detail(
          "Memories stay in your local library. Select one explicitly to include it in a question.")
        HStack {
          Button("Manage memories") { openWorkspace("Memory") }
          Button("Export library", action: model.exportLibrary).disabled(model.store == nil)
        }
        rowDivider
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text("Selected context")
            detail(model.contextTitle.isEmpty ? "Nothing selected" : model.contextTitle)
          }
          Spacer(minLength: 10)
          Button("Clear", action: model.clearContext)
            .disabled(
              model.contextTitle.isEmpty && model.selectedContext.isEmpty && model.evidence == nil)
        }
        detail(
          "Screen frames stay in memory. Provider credentials stay in macOS Keychain. Your library is in ~/Library/Application Support/OpenCompanion."
        )
      }
      settingsGroup("Diagnostics") {
        detail("Export host timing events without prompts or credentials.")
        Button("Export diagnostics", action: model.exportDiagnostics)
      }
    }
  }

  private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 14) {
      Text(title).font(.system(size: 12, weight: .semibold, design: .rounded))
        .foregroundStyle(SettingsColors.secondary).accessibilityAddTraits(.isHeader)
      content()
    }
    .frame(maxWidth: .infinity, alignment: .leading).padding(18)
    .background(SettingsColors.inset, in: RoundedRectangle(cornerRadius: 14))
    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.045)))
  }

  private var rowDivider: some View { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }

  private func detail(_ text: String) -> some View {
    Text(text).font(.system(size: 11, design: .rounded))
      .foregroundStyle(SettingsColors.secondary).fixedSize(horizontal: false, vertical: true)
  }

  private func instruction(_ title: String, detail text: String, symbol: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(SettingsColors.secondary)
        .frame(width: 20).padding(.top, 2)
      VStack(alignment: .leading, spacing: 5) {
        Text(title).fontWeight(.medium)
        detail(text)
      }
    }
  }

  private func settingsField<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 7) {
      Text(title).font(.system(size: 12, weight: .medium, design: .rounded))
      content().textFieldStyle(.roundedBorder)
    }
  }

  private func shortcutEditor(_ title: String, shortcut: Binding<GlobalShortcut>) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(title).fontWeight(.medium)
        Spacer(minLength: 8)
        Text(shortcut.wrappedValue.displayName).foregroundStyle(SettingsColors.secondary)
        Picker("\(title) key", selection: shortcut.key) {
          ForEach(ShortcutKey.allCases) { Text($0.rawValue).tag($0) }
        }.labelsHidden().frame(width: 74)
      }
      HStack(spacing: 12) {
        modifier("Command", .command, shortcut: shortcut)
        modifier("Shift", .shift, shortcut: shortcut)
        modifier("Option", .option, shortcut: shortcut)
        modifier("Control", .control, shortcut: shortcut)
      }.toggleStyle(.checkbox).font(.system(size: 11, design: .rounded))
    }
  }

  private func modifier(
    _ title: String, _ modifier: ShortcutModifiers, shortcut: Binding<GlobalShortcut>
  ) -> some View {
    Toggle(
      title,
      isOn: Binding(
        get: { shortcut.wrappedValue.modifiers.contains(modifier) },
        set: { enabled in
          if enabled {
            shortcut.wrappedValue.modifiers.insert(modifier)
          } else {
            shortcut.wrappedValue.modifiers.remove(modifier)
          }
        }))
  }

  private func permissionRow(
    _ title: String, status: String, granted: Bool, explanation: String,
    buttonTitle: String = "Settings…",
    action: @escaping () -> Void
  ) -> some View {
    HStack(alignment: .top, spacing: 14) {
      VStack(alignment: .leading, spacing: 5) {
        Text(title).fontWeight(.medium)
        detail(explanation)
        Label(status, systemImage: granted ? "checkmark.circle" : "circle")
          .font(.system(size: 10, design: .rounded)).foregroundStyle(SettingsColors.secondary)
      }
      Spacer(minLength: 8)
      Button(buttonTitle, action: action)
        .accessibilityLabel("\(title) permission settings")
    }
  }

  private func saveProviderSettings() {
    model.error = nil
    model.saveSettings()
    feedbackIsError = model.error != nil
    feedback = model.error ?? model.notice
  }

  private func saveShortcuts() {
    do {
      try shortcuts.save()
      feedbackIsError = false
      feedback = "Shortcuts saved. \(model.voiceShortcutStatus)"
    } catch {
      feedbackIsError = true
      feedback = error.localizedDescription
    }
  }

  private func openWorkspace(_ section: String) {
    if let openDestination {
      openDestination(section)
      return
    }
    model.section = section
    model.onOpen?()
  }

  private func openPrivacy(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
      NSWorkspace.shared.open(url)
    }
  }

  private var versionDescription: String {
    guard
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        as? String
    else {
      return "Development build"
    }
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    return build.map { "Version \(version) (\($0))" } ?? "Version \(version)"
  }

  @ViewBuilder private func languagePicker(_ locales: [Locale]) -> some View {
    if locales.isEmpty {
      detail(VoiceRecognitionLanguage.noLanguagesMessage)
    } else {
      let selected = VoiceRecognitionLanguage.match(speechLocale, in: locales)
      let selection = Binding(
        get: { selected?.identifier ?? speechLocale },
        set: { speechLocale = $0 })
      Text("Recognition language").fontWeight(.medium)
      Picker("Recognition language", selection: selection) {
        if selected == nil {
          let name = VoiceRecognitionLanguage.name(Locale(identifier: speechLocale))
          Text("\(name) is unavailable").tag(speechLocale).disabled(true)
        }
        ForEach(locales, id: \.identifier) { locale in
          Text(VoiceRecognitionLanguage.name(locale)).tag(locale.identifier)
        }
      }
      .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityIdentifier("companion.settings.speechLocale")
      if selected == nil { detail("Choose another language before your next recording.") }
    }
  }
}

private enum CompanionSettingsPage: String, CaseIterable, Identifiable {
  case general = "General"
  case voice = "Voice"
  case cursor = "Cursor"
  case shortcuts = "Shortcuts"
  case providers = "Providers"
  case connections = "Connections"
  case privacy = "Privacy & memory"
  var id: String {
    switch self {
    case .general: "general"
    case .voice: "voice"
    case .cursor: "cursor"
    case .shortcuts: "shortcuts"
    case .providers: "providers"
    case .connections: "connections"
    case .privacy: "privacy"
    }
  }
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .voice: "waveform"
    case .cursor: "cursorarrow"
    case .shortcuts: "command"
    case .providers: "sparkles"
    case .connections: "point.3.connected.trianglepath.dotted"
    case .privacy: "hand.raised"
    }
  }
  var detail: String {
    switch self {
    case .general: "Your companion and screen preferences."
    case .voice: "How you speak to OpenCompanion and hear its replies."
    case .cursor: "A small companion, right where you are."
    case .shortcuts: "Make room for the shortcuts you already use."
    case .providers: "Choose what powers your conversations."
    case .connections: "Connect the browser and tools you choose."
    case .privacy: "Choose access, manage memory, and keep your data close."
    }
  }
}

private enum SettingsColors {
  static let background = Color(white: 0.105)
  static let sidebar = Color(white: 0.105)
  static let inset = Color(white: 0.14)
  static let text = Color(white: 0.95)
  static let secondary = Color(white: 0.61)
  static let accent = Color(red: 0.65, green: 0.81, blue: 0.96)
}

struct CompanionPermissionSnapshot {
  let microphone: String
  let microphoneAllowed: Bool
  let canRequestMicrophone: Bool
  let speech: String
  let speechAllowed: Bool
  let canRequestSpeech: Bool
  let screen: Bool
  let accessibility: Bool
  let input: Bool

  static func current() -> Self {
    let microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    let speechStatus = SFSpeechRecognizer.authorizationStatus()
    let microphone: String =
      switch microphoneStatus {
      case .authorized: "Allowed"
      case .notDetermined: "Not requested yet"
      case .denied: "Not allowed"
      case .restricted: "Restricted by macOS"
      @unknown default: "Unknown"
      }
    let speech: String =
      switch speechStatus {
      case .authorized: "Allowed"
      case .notDetermined: "Not requested yet"
      case .denied: "Not allowed"
      case .restricted: "Restricted by macOS"
      @unknown default: "Unknown"
      }
    return Self(
      microphone: microphone, microphoneAllowed: microphoneStatus == .authorized,
      canRequestMicrophone: microphoneStatus == .notDetermined,
      speech: speech, speechAllowed: speechStatus == .authorized,
      canRequestSpeech: speechStatus == .notDetermined,
      screen: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
      input: CGPreflightListenEventAccess())
  }
}

@MainActor private struct CompanionBrowserSettings: View {
  @ObservedObject var browser: BrowserBridge
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      Label(browser.status, systemImage: browser.running ? "checkmark.circle" : "circle")
        .font(.system(size: 12, weight: .medium, design: .rounded)).textSelection(.enabled)
      Text(
        "Start the bridge, then connect a tab from the OpenCompanion extension. Only tabs you connect are available."
      )
      .font(.system(size: 11, design: .rounded)).foregroundStyle(SettingsColors.secondary)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button(browser.running ? "Stop bridge" : "Start bridge") {
          if browser.running { browser.stop() } else { browser.start() }
        }
        Link(
          "Extension guide",
          destination: URL(
            string: "https://github.com/Nithesh8678/opencompanion/blob/main/docs/BROWSER.md")!)
      }
      if browser.running {
        Text("\(browser.tabs.count) connected \(browser.tabs.count == 1 ? "tab" : "tabs")")
          .font(.system(size: 11, design: .rounded)).foregroundStyle(SettingsColors.secondary)
      }
    }
  }
}
