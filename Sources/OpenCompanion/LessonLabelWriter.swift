import AppKit

/// Keep final label bounds stable while the pen advances by whole graphemes.
/// Repeated renders and camera movement must never restart a completed label.
@MainActor final class LessonLabelWriter {
  private var targets: [String: String] = [:]
  private var prefixes: [String: String] = [:]
  private var queue: [String] = []
  private var task: Task<Void, Never>?
  var paused: () -> Bool = { false }
  var draw: ((String, String) -> Void)?
  var finished: (() -> Void)?
  var isWriting: Bool { task != nil }
  func visible(_ id: String) -> String? { prefixes[id] }

  func reset() {
    task?.cancel()
    task = nil
    targets = [:]
    prefixes = [:]
    queue = []
  }

  func reconcile(_ labels: [(String, String)], animated: Bool) {
    let next = Dictionary(uniqueKeysWithValues: labels)
    guard next != targets || (!animated && isWriting) else { return }
    let wasWriting = isWriting
    if !animated {
      reset()
      targets = next
      prefixes = next
      for (id, text) in labels { draw?(id, text) }
      if wasWriting { finished?() }
      return
    }
    queue.removeAll { next[$0] != targets[$0] }
    prefixes = prefixes.filter { next[$0.key] != nil }
    for (id, text) in labels where targets[id] != text {
      let previous = prefixes[id] ?? ""
      prefixes[id] = text.hasPrefix(previous) ? previous : ""
      if prefixes[id] != text { queue.append(id) }
    }
    targets = next
    guard task == nil, !queue.isEmpty else { return }
    task = Task { @MainActor [weak self] in
      var current: String?
      while !Task.isCancelled {
        guard let self else { return }
        guard let id = self.queue.first, let text = self.targets[id] else {
          self.task = nil
          self.finished?()
          return
        }
        if self.paused() {
          current = nil
          try? await Task.sleep(for: .milliseconds(32))
          continue
        }
        var prefix = self.prefixes[id] ?? ""
        let starting = current != id
        current = id
        if !starting {
          prefix.append(
            contentsOf: text.dropFirst(prefix.count).prefix(max(1, (text.count + 54) / 55)))
          self.prefixes[id] = prefix
        }
        self.draw?(id, prefix)
        if prefix == text { self.queue.removeFirst() }
        try? await Task.sleep(for: .milliseconds(starting ? 230 : 29))
      }
    }
  }

  /// CATextLayer wraps at its local width. Measure the last insertion point
  /// in that coordinate space before projecting through any parent transforms.
  static func tip(in layer: CATextLayer, prefix: String) -> CGPoint {
    let font = layer.font as? NSFont ?? .systemFont(ofSize: layer.fontSize)
    let storage = NSTextStorage(string: prefix, attributes: [.font: font])
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: max(1, layer.bounds.width), height: 100000))
    container.lineFragmentPadding = 0
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    layout.ensureLayout(for: container)
    let rect =
      layout.numberOfGlyphs == 0 || prefix.last?.isNewline == true
      ? layout.extraLineFragmentRect
      : layout.lineFragmentUsedRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
    return CGPoint(
      x: min(layer.bounds.width, rect.maxX),
      y: min(layer.bounds.height, rect.minY + font.ascender))
  }
}
