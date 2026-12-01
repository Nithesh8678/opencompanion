import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

struct CursorRetargetingTests {
  @Test func headingTakesShortArcAndRetargetsWithItsPaintedAngularVelocity() {
    var heading = CursorHeading()
    let degree = CGFloat.pi / 180
    for _ in 0..<120 {
      heading.update(toward: 179 * degree, elapsed: 1.0 / 120, reduceMotion: false)
    }
    heading.update(toward: -179 * degree, elapsed: 1.0 / 120, reduceMotion: false)
    #expect(heading.radians > 179 * degree && heading.radians < 181 * degree)
    #expect(heading.radiansPerSecond > 0 && !heading.isSettled)
    let painted = heading.radians
    let velocity = heading.radiansPerSecond
    heading.update(toward: 0, elapsed: 0, reduceMotion: false)
    #expect(heading.radians == painted && heading.radiansPerSecond == velocity)
    for _ in 0..<120 { heading.update(toward: 0, elapsed: 1.0 / 120, reduceMotion: false) }
    #expect(heading.isSettled && heading.radians == 0 && heading.radiansPerSecond == 0)
  }

  @Test func headingIsCadenceIndependentAndReducedMotionClearsResidualSpin() {
    var regular = CursorHeading()
    var irregular = CursorHeading()
    for _ in 0..<6 { regular.update(toward: -2, elapsed: 1.0 / 120, reduceMotion: false) }
    for dt in [0.005, 0.030, 0.015] {
      irregular.update(toward: -2, elapsed: dt, reduceMotion: false)
    }
    #expect(abs(regular.radians - irregular.radians) < 1e-10)
    #expect(abs(regular.radiansPerSecond - irregular.radiansPerSecond) < 1e-10)
    #expect(!regular.isSettled)
    regular.update(toward: 1.8, elapsed: 0, reduceMotion: true)
    #expect(regular.isSettled && regular.radians == 0 && regular.radiansPerSecond == 0)
    regular.update(toward: .nan, elapsed: 0.02, reduceMotion: false)
    #expect(regular.isSettled && regular.radians == 0)
  }

  @Test func rotationAboutASceneTipCarriesTheMatchingBodyVelocityIntoARetarget() {
    var heading = CursorHeading()
    heading.update(toward: 2.4, elapsed: 0.025, reduceMotion: false)
    let velocity = heading.sceneCenterVelocity
    let offset = heading.sceneCenterOffset
    let dt = 1e-7
    heading.update(toward: 2.4, elapsed: dt, reduceMotion: false)
    let next = heading.sceneCenterOffset
    #expect(velocity != .zero)
    #expect(abs((next.x - offset.x) / dt - velocity.x) < 0.005)
    #expect(abs((next.y - offset.y) / dt - velocity.y) < 0.005)
  }

  @Test func analyticVelocityMatchesActualCurveMotionAndRetargetPreservesIt() {
    let original = CursorFlight(start: .init(x: -300, y: 100), end: .init(x: 500, y: -80))
    let progress = 0.4
    let velocity = original.velocity(at: progress)
    let epsilon = 0.000001
    let a = original.point(at: progress - epsilon)
    let b = original.point(at: progress + epsilon)
    let numerical = CGPoint(
      x: (b.x - a.x) / (2 * epsilon * original.duration),
      y: (b.y - a.y) / (2 * epsilon * original.duration))
    #expect(hypot(numerical.x - velocity.x, numerical.y - velocity.y) < 0.001)
    let painted = original.point(at: progress)
    let next = original.retargeted(from: painted, to: .init(x: -400, y: -100), at: progress)
    #expect(next.point(at: 0) == painted && next.velocity(at: 0) == velocity)
    #expect(next.point(at: 1) == next.end && next.velocity(at: 1) == .zero)
  }

  @Test func explicitPaintedPoseDoesNotSnapBackToTheAnalyticOldOrigin() {
    let flight = CursorFlight(start: .zero, end: .init(x: 800, y: 0))
    let painted = CGPoint(x: 210.5, y: 13)
    let retargeted = flight.retargeted(from: painted, to: .init(x: 0, y: -300), at: 0.3)
    #expect(retargeted.point(at: 0) == painted)
    #expect(retargeted.velocity(at: 0) == flight.velocity(at: 0.3))
    for step in 0...100 {
      let point = retargeted.point(at: Double(step) / 100)
      #expect(point.x.isFinite && point.y.isFinite)
    }
  }

  @Test func repeatedOwnedProjectionUpdatesPreserveVelocityAndReduceMotionSnaps() throws {
    let document = try SceneDocument(
      id: "public-motion",
      nodes: [
        .init(
          id: "body", kind: .mesh, fill: "#778899", spatial3D: .init(geometry: .sphere(radius: 1)))
      ]
    ).validated()
    let authority = try SceneFocusAuthority.make(
      presentationLease: UUID(), generation: 1,
      beatID: UUID(), document: document, focusID: "body")
    let bounds = CGRect(x: -900, y: -300, width: 800, height: 600)
    var visit = try #require(
      SceneCursorVisit(
        authority: authority, from: .init(x: -1000, y: 0),
        point: .init(x: -200, y: 0), bounds: bounds, at: 10))
    for index in 1...30 {
      let now = 10 + Double(index) / 60
      let before = try #require(visit.pose(at: now))
      let updated = visit.update(
        authority: authority,
        point: .init(x: -200 - Double(index) * 3, y: Double(index)), bounds: bounds, at: now)
      let after = try #require(visit.pose(at: now))
      #expect(updated && after.point == before.point && after.velocity == before.velocity)
    }
    let final = try #require(visit.pose(at: 12))
    #expect(!final.travelling && final.velocity == .zero)
    let snap = try #require(visit.pose(at: 10.5, reduceMotion: true))
    #expect(!snap.travelling && snap.velocity == .zero)
  }
}
