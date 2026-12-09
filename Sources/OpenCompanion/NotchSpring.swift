import Foundation

/// Closed-form spring motion. It is stable at uneven display
/// intervals and preserves velocity when the target reverses mid-flight.
struct NotchSpring: Sendable {
  private(set) var value: Double
  private(set) var velocity: Double = 0
  var target: Double
  let frequency: Double

  init(_ value: Double, frequency: Double = 24, velocity: Double = 0) {
    self.velocity = velocity
    self.value = value
    target = value
    self.frequency = frequency
  }

  mutating func advance(by delta: Double, compactIsland: Bool = false) {
    guard delta.isFinite, delta > 0 else { return }
    // Fit to the public camera-island closing sequence. The ordinary shell
    // and pointer retain their own critically damped response.
    if compactIsland {
      let omega = 15.4
      let damping = omega * 0.84
      let oscillation = sqrt(omega * omega - damping * damping)
      let decay = exp(-damping * delta)
      guard decay > 0 else {
        value = target
        velocity = 0
        return
      }
      let cosine = cos(oscillation * delta)
      let sine = sin(oscillation * delta) / oscillation
      let offset = value - target
      value = target + decay * (offset * cosine + (velocity + damping * offset) * sine)
      velocity = decay * (velocity * cosine - (damping * velocity + omega * omega * offset) * sine)
      return
    }
    let offset = value - target
    let c = velocity + frequency * offset
    let decay = exp(-frequency * delta)
    value = target + (offset + c * delta) * decay
    velocity = (velocity - frequency * c * delta) * decay
  }

  var isSettled: Bool { abs(value - target) < 0.08 && abs(velocity) < 1.5 }
}
