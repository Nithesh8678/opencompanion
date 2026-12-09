import SwiftUI

enum WorkspacePalette {
  static let sidebar = Color(red: 0.075, green: 0.078, blue: 0.085)
  static let background = Color(red: 0.105, green: 0.11, blue: 0.12)
  static let surface = Color(red: 0.15, green: 0.155, blue: 0.17)
  static let raised = Color(red: 0.19, green: 0.195, blue: 0.21)
  static let text = Color(red: 0.94, green: 0.945, blue: 0.95)
  static let secondary = Color(red: 0.60, green: 0.62, blue: 0.66)
  static let blue = Color(red: 0.43, green: 0.70, blue: 0.98)
  static let paper = Color(red: 0.91, green: 0.915, blue: 0.89)
}

/// Shared conversation content for the attached shell and the full workspace.
/// Each host supplies its own header/composer. Incoming thoughts follow only
/// while the reader remains near the live edge; a new user turn follows itself.
struct CompanionTranscriptView: View {
  @ObservedObject var model: AppModel
  var drawsBackground = true
  var showsFollowUps = true
  @State private var followsLiveEdge = true
  @State private var settlingScroll = false
  @State private var scrollGeneration = 0
  @State private var observedBounds: CGRect?
  @State private var observedViewport = CGSize.zero
  @Namespace private var scrollSpace
  private let liveEdge = "opencompanion.transcript.live-edge"

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        if drawsBackground { WorkspaceDotField() }
        if model.messages.isEmpty {
          emptyConversation
        } else {
          ScrollViewReader { proxy in
            ScrollView {
              VStack(spacing: 0) {
                LazyVStack(alignment: .leading, spacing: 15) {
                  ForEach(TranscriptRows(messages: model.messages, busy: model.busy)) { row in
                    TranscriptBubble(model: model, line: row.line)
                  }
                  if showsFollowUps { FollowUpPills(model: model) }
                }.padding(.horizontal, geometry.size.width < 540 ? 18 : 30)
                  .padding(.vertical, 24).frame(maxWidth: 900)
                  .frame(maxWidth: .infinity)
                // Both this target and the content geometry stay mounted even
                // when the reader is far above the lazy message rows.
                Color.clear.frame(height: 1).id(liveEdge)
              }.background {
                GeometryReader { content in
                  Color.clear.preference(
                    key: TranscriptEdgePreference.self,
                    value: content.frame(in: .named(scrollSpace)))
                }
              }
            }.coordinateSpace(name: scrollSpace)
              .onPreferenceChange(TranscriptEdgePreference.self) { bounds in
                guard let bounds, bounds.maxY.isFinite else { return }
                let previous = observedBounds
                observedBounds = bounds
                // The bubble already interpolates its height on each frame. Follow
                // that displacement directly so another scroll animation cannot lag.
                if followsLiveEdge, let previous, bounds.height > previous.height,
                  bounds.minY <= previous.minY + 1, bounds.maxY > geometry.size.height + 0.5
                {
                  proxy.scrollTo(liveEdge, anchor: .bottom)
                } else if !settlingScroll, observedViewport == geometry.size {
                  followsLiveEdge = bounds.maxY <= geometry.size.height + 80
                }
              }
              .onAppear {
                observedViewport = geometry.size
                follow(using: proxy)
              }
              .onChange(of: geometry.size) { _, size in
                observedViewport = size
                if followsLiveEdge { follow(using: proxy) }
              }
              .onChange(of: settlingScroll) { _, settling in
                if !settling, let bottom = observedBounds?.maxY {
                  // Do not lose a wheel/trackpad position update which arrived
                  // while a scheduled programmatic scroll was settling.
                  followsLiveEdge = bottom <= geometry.size.height + 80
                }
              }
              .onChange(of: model.messages.first?.id) { _, _ in
                // Opening another saved conversation starts at its live edge.
                follow(using: proxy)
              }
              .onChange(of: model.messages.last?.id) { _, _ in
                if followsLiveEdge || model.messages.last?.role == "user" { follow(using: proxy) }
              }
              .onChange(of: model.messages.last?.text) { _, _ in
                if followsLiveEdge { follow(using: proxy) }
              }
              .onChange(of: model.busy) { _, _ in
                if followsLiveEdge { follow(using: proxy) }
              }
              .overlay(alignment: .bottom) {
                if !followsLiveEdge {
                  Button {
                    follow(using: proxy)
                  } label: {
                    Label("Latest", systemImage: "arrow.down")
                      .font(.system(size: 11, weight: .medium))
                      .padding(.horizontal, 12).padding(.vertical, 7)
                      .background(WorkspacePalette.raised, in: Capsule())
                      .overlay(Capsule().stroke(.white.opacity(0.12)))
                  }.buttonStyle(.plain).foregroundStyle(WorkspacePalette.text)
                    .padding(.bottom, 12)
                }
              }
          }
        }
      }
    }.accessibilityIdentifier("companion.transcript")
  }

  private var emptyConversation: some View {
    VStack(spacing: 12) {
      Image(systemName: "sparkle").font(.system(size: 29, weight: .light))
        .foregroundStyle(WorkspacePalette.blue)
      Text("A little room to think.").font(.system(size: 24, weight: .medium, design: .rounded))
        .foregroundStyle(WorkspacePalette.text)
      Text("Ask a question, bring some context, or talk it through.")
        .font(.system(size: 12)).foregroundStyle(WorkspacePalette.secondary)
        .multilineTextAlignment(.center)
    }.padding(26).frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func follow(using proxy: ScrollViewProxy) {
    scrollGeneration += 1
    let generation = scrollGeneration
    followsLiveEdge = true
    settlingScroll = true
    Task { @MainActor in
      await Task.yield()
      guard generation == scrollGeneration else { return }
      proxy.scrollTo(liveEdge, anchor: .bottom)
      await Task.yield()
      if generation == scrollGeneration { settlingScroll = false }
    }
  }
}

/// Both the notch and transcript invoke the same generation-bound selection.
struct FollowUpPills: View {
  @ObservedObject var model: AppModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      if let row = model.availableFollowUps {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 6) { buttons(row) }.fixedSize(horizontal: true, vertical: false)
          VStack(alignment: .leading, spacing: 4) { buttons(row) }
        }
        .id(row.id)
        .background {
          FollowUpVisibilityReceipt(model: model, rowID: row.id)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggested next steps")
        .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
      }
    }.animation(Self.revealAnimation(reduceMotion: reduceMotion), value: model.availableFollowUps?.id)
  }

  static func revealAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.08)
  }

  @ViewBuilder private func buttons(_ row: FollowUpRow) -> some View {
    ForEach(row.questions, id: \.self) { question in
      FollowUpButton(question: question) {
        model.chooseFollowUp(question, rowID: row.id)
      }
    }
  }
}

/// A real button also receives the first click in the nonactivating notch row.
/// Its title is both the visible request and the native accessibility label.
private struct FollowUpButton: NSViewRepresentable {
  let question: String
  let choose: () -> Void

  func makeNSView(context: Context) -> PillButton { PillButton(frame: .zero) }
  func updateNSView(_ button: PillButton, context: Context) {
    button.choose = choose
    guard button.title != question else { return }
    button.attributedTitle = NSAttributedString(string: question, attributes: [
      .font: NSFont.systemFont(ofSize: 12, weight: .medium),
      .foregroundColor: NSColor(srgbRed: 0.94, green: 0.945, blue: 0.95, alpha: 1),
    ])
    button.setAccessibilityLabel(question)
    button.setAccessibilityHelp("Ask this follow-up question")
    button.invalidateIntrinsicContentSize()
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: PillButton, context: Context) -> CGSize? {
    nsView.size(constrainedTo: proposal.width)
  }

  final class PillButton: NSButton {
    var choose: (() -> Void)?

    override init(frame: NSRect) {
      super.init(frame: frame)
      title = ""
      isBordered = false
      alignment = .center
      cell?.wraps = true
      focusRingType = .exterior
      setButtonType(.momentaryPushIn)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      target = self
      action = #selector(pressed)
      wantsLayer = true
      layer?.backgroundColor = NSColor(srgbRed: 0.19, green: 0.195, blue: 0.21, alpha: 1).cgColor
    }

    required init?(coder: NSCoder) { return nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
      guard isEnabled, let choose else { return false }
      choose()
      return true
    }
    override func layout() {
      super.layout()
      layer?.cornerRadius = bounds.height / 2
    }
    override var intrinsicContentSize: NSSize { size(constrainedTo: nil) }
    func size(constrainedTo maximum: CGFloat?) -> CGSize {
      let natural = ceil(attributedTitle.size().width) + 24
      let width = min(natural, max(25, maximum ?? natural))
      let text = attributedTitle.boundingRect(
        with: CGSize(width: width - 24, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading])
      return CGSize(width: width, height: max(28, ceil(text.height) + 13))
    }
    @objc private func pressed() { choose?() }
  }
}

/// An offscreen SwiftUI subtree can be mounted for the notch fold animation.
/// The host selects the exposed page; this probe also checks its real AppKit
/// window and clipped bounds before an untapped row can count toward cooldown.
private struct FollowUpVisibilityReceipt: NSViewRepresentable {
  let model: AppModel
  let rowID: UUID

  func makeNSView(context: Context) -> ReceiptView { ReceiptView() }
  func updateNSView(_ view: ReceiptView, context: Context) {
    view.model = model
    if view.rowID != rowID { view.rowID = rowID; view.reported = false }
    view.checkVisibility()
  }

  final class ReceiptView: NSView {
    weak var model: AppModel?
    var rowID: UUID?
    var reported = false
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification,
                                                object: nil)
      if let window {
        NotificationCenter.default.addObserver(
          self, selector: #selector(occlusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification,
          object: window)
      }
      checkVisibility()
    }
    override func layout() { super.layout(); checkVisibility() }
    override func viewWillDraw() { super.viewWillDraw(); checkVisibility() }
    @objc private func occlusionChanged(_ notification: Notification) { checkVisibility() }

    func checkVisibility() {
      guard !reported, let rowID, let model, model.availableFollowUps?.id == rowID,
        let window, window.isVisible, !window.isMiniaturized, window.alphaValue > 0.95,
        window.isOnActiveSpace, window.occlusionState.contains(.visible),
        !isHiddenOrHasHiddenAncestor, bounds.width >= 1, bounds.height >= 1,
        visibleRect.contains(CGPoint(x: bounds.midX, y: bounds.midY))
      else { return }
      let midpoint = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
      let screenPoint = window.convertPoint(toScreen: midpoint)
      guard NSScreen.screens.contains(where: { $0.frame.contains(screenPoint) }) else { return }
      var ancestor: NSView? = self
      while let view = ancestor {
        guard view.alphaValue > 0.95 else { return }
        ancestor = view.superview
      }
      reported = true
      model.didShowFollowUps(rowID)
    }
  }
}

private struct TranscriptEdgePreference: PreferenceKey {
  static let defaultValue: CGRect? = nil
  static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
    if let next = nextValue() { value = next }
  }
}

/// The waiting dots and the first accepted answer share one row. Additional
/// semantic units keep their own IDs. No placeholder enters storage or history.
struct TranscriptRows: RandomAccessCollection {
  enum ID: Hashable {
    case message(UUID)
    case reply(to: UUID)
  }
  struct Row: Identifiable {
    let id: ID
    let line: ChatLine?
  }
  let messages: [ChatLine]
  let busy: Bool
  var startIndex: Int { 0 }
  var endIndex: Int { messages.count + (busy && messages.last?.role == "user" ? 1 : 0) }

  subscript(index: Int) -> Row {
    if index == messages.count {
      return Row(id: .reply(to: messages[index - 1].id), line: nil)
    }
    let line = messages[index]
    if index > 0, line.role == "assistant", messages[index - 1].role == "user" {
      return Row(id: .reply(to: messages[index - 1].id), line: line)
    }
    return Row(id: .message(line.id), line: line)
  }
}

/// Size the answer at its final wrapping width throughout the reveal. Animating
/// the proposal itself would reflow words on every frame, especially in the notch.
struct ReplyLayout: Layout {
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let text = subviews.first else { return .zero }
    let size = text.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
    let t = min(1, max(0, progress))
    return CGSize(width: 30 + (size.width - 30) * t, height: 17 + (size.height - 17) * t)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(
      at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: proposal.width, height: nil))
  }
}

/// Sweep the leading edge through successive lines. Bound the stagger so
/// long replies become selectable as quickly as short ones.
struct ReplyReveal: Shape {
  var progress: CGFloat
  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func path(in rect: CGRect) -> Path {
    guard progress > 0, !rect.isEmpty else { return Path() }
    if progress >= 1 { return Path(rect) }
    var path = Path()
    let step = max(21, ceil(rect.height / 32))
    for y in stride(from: rect.minY, to: rect.maxY, by: step) {
      let offset = 0.5 * (y - rect.minY) / rect.height
      let fraction = min(1, max(0, (progress - offset) * 2))
      path.addRect(CGRect(x: rect.minX, y: y, width: rect.width * fraction,
                         height: min(step, rect.maxY - y)))
    }
    return path
  }
}

private struct DotStretch: ViewModifier {
  let scale: CGFloat
  func body(content: Content) -> some View {
    content.scaleEffect(x: scale, y: 1, anchor: .leading)
  }
}

private struct TypingDots: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
      let phase = tick.date.timeIntervalSinceReferenceDate * 5
      HStack(spacing: 5) {
        ForEach(0..<3) { index in
          let pulse = reduceMotion ? 1 : (1 + cos(phase - Double(index) * 0.9)) / 2
          Circle().fill(WorkspacePalette.text).frame(width: 6, height: 6)
            .opacity(0.4 + 0.6 * pulse).offset(y: reduceMotion ? 0 : 1 - 2 * pulse)
        }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Preparing a response")
  }
}

private struct TranscriptBubble: View {
  @ObservedObject var model: AppModel
  let line: ChatLine?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var isUser: Bool { line?.role == "user" }
  private var playing: Bool { model.replayedDrawingID == line?.id && model.presentingExplanation }
  var body: some View {
    HStack(alignment: .bottom, spacing: 0) {
      if isUser { Spacer(minLength: 55) }
      VStack(alignment: .leading, spacing: 7) {
        if !isUser {
          Text("OpenCompanion").font(.system(size: 10, weight: .medium))
            .foregroundStyle(WorkspacePalette.secondary)
        }
        ReplyLayout(progress: line == nil ? 0 : 1) {
          Text(line?.text ?? "").font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
            .foregroundStyle(
              isUser ? Color(red: 0.08, green: 0.14, blue: 0.21) : WorkspacePalette.text
            )
            .mask(ReplyReveal(progress: line == nil ? 0 : 1))
            .accessibilityHidden(line == nil)
        }
          .clipped()
          .overlay(alignment: .topLeading) {
            if line == nil {
              TypingDots().frame(width: 30, height: 17)
                .transition(.opacity.combined(with: .modifier(
                  active: DotStretch(scale: 3), identity: DotStretch(scale: 1))))
            }
          }
          .padding(.horizontal, 16).padding(.vertical, 12)
          .background {
            if isUser {
              RoundedRectangle(cornerRadius: 17)
                .fill(
                  LinearGradient(
                    colors: [Color(red: 0.70, green: 0.86, blue: 1), WorkspacePalette.blue],
                    startPoint: .top, endPoint: .bottom))
            } else {
              RoundedRectangle(cornerRadius: 17).fill(WorkspacePalette.surface)
            }
          }
          .overlay {
            RoundedRectangle(cornerRadius: 17)
              .stroke(.white.opacity(isUser ? 0.25 : 0.06), lineWidth: 0.7)
          }
          .animation(reduceMotion ? nil : .spring(duration: 0.44, bounce: 0.04), value: line == nil)
        if let line, !isUser, line.drawing != nil {
          Button {
            if playing { model.stop() } else { model.replayDrawing(messageID: line.id) }
          } label: {
            Label(
              playing ? "Stop replay" : "Replay drawing",
              systemImage: playing ? "stop.fill" : "arrow.counterclockwise")
              .font(.system(size: 12, weight: .medium))
              .padding(.horizontal, 12).padding(.vertical, 7)
              .background(WorkspacePalette.raised, in: Capsule())
          }
          .buttonStyle(.plain)
          .disabled(model.busy || model.listening || model.pushToTalkActive)
          .accessibilityIdentifier("chat.drawing.\(line.id)")
          .help(playing ? "Stop this drawing" : "Play the original drawing and explanation again")
        }
      }.frame(maxWidth: 700, alignment: isUser ? .trailing : .leading)
      if !isUser { Spacer(minLength: 45) }
    }.frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
      .accessibilityElement(children: line?.drawing == nil ? .combine : .contain)
  }
}

/// A static, low-contrast ground. It has no animation clock or per-frame state.
struct WorkspaceDotField: View {
  var body: some View {
    Canvas { context, size in
      let step: CGFloat = 15
      var dots = Path()
      for x in stride(from: CGFloat(8), to: size.width, by: step) {
        for y in stride(from: CGFloat(8), to: size.height, by: step) {
          dots.addEllipse(in: CGRect(x: x, y: y, width: 1, height: 1))
        }
      }
      context.fill(dots, with: .color(.white.opacity(0.055)))
    }.background(WorkspacePalette.background).allowsHitTesting(false).accessibilityHidden(true)
  }
}

/// An original, slightly irregular paper edge for a selected workspace row.
struct WorkspacePaperShape: Shape {
  func path(in rect: CGRect) -> Path {
    Path { path in
      path.move(to: CGPoint(x: 3, y: 1))
      path.addLine(to: CGPoint(x: rect.width * 0.42, y: 0))
      path.addLine(to: CGPoint(x: rect.width - 2, y: 2))
      path.addLine(to: CGPoint(x: rect.width, y: rect.height * 0.58))
      path.addLine(to: CGPoint(x: rect.width - 3, y: rect.height - 1))
      path.addLine(to: CGPoint(x: rect.width * 0.57, y: rect.height))
      path.addLine(to: CGPoint(x: 1, y: rect.height - 2))
      path.addLine(to: CGPoint(x: 0, y: rect.height * 0.38))
      path.closeSubpath()
    }
  }
}
