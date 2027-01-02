import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import scuba

@Suite struct WatchTests {
  private func frame(_ width: Int, _ height: Int, paint: CGRect? = nil) -> Frame {
    var pixels = [UInt8](repeating: 60, count: width * height * 4)
    if let paint {
      for y in Int(paint.minY)..<Int(paint.maxY) {
        for x in Int(paint.minX)..<Int(paint.maxX) { pixels[(y * width + x) * 4 + 1] = 220 }
      }
    }
    return Frame(pixels: pixels, width: width, height: height, at: 0)
  }

  @Test func seesAPartOfTheScreenChange() {
    #expect(changed(frame(100, 80), frame(100, 80, paint: CGRect(x: 40, y: 20, width: 12, height: 12))))
  }

  @Test func ignoresFramesThatLookTheSame() {
    #expect(!changed(frame(100, 80), frame(100, 80)))
    #expect(!changed(frame(100, 80), frame(100, 80, paint: CGRect(x: 10, y: 10, width: 1, height: 1))))
  }

  private func at(_ time: TimeInterval, _ frame: Frame) -> Frame {
    Frame(pixels: frame.pixels, width: frame.width, height: frame.height, at: time)
  }

  private let blink = CGRect(x: 40, y: 20, width: 12, height: 12)

  /// Does something with the front window on the second display, then changes one display, and says if Scuba noticed.
  private func notices(changeOn display: Int, alreadyMoving: Bool = false) -> Bool {
    let pulse = Pulse([], front: { 1 })
    defer { pulse.end() }
    for turn in 0..<(alreadyMoving ? 6 : 1) {
      for each in 0...1 { pulse.see(frame(100, 80, paint: turn % 2 == 1 ? blink : nil), on: each) }
    }
    pulse.act()
    pulse.see(at(CACurrentMediaTime() + 10, frame(100, 80, paint: alreadyMoving ? nil : blink)), on: display)
    Thread.sleep(forTimeInterval: 0.02)
    return !pulse.still(for: 0.01)
  }

  @Test func followsTheDisplayWithTheFrontWindow() {
    #expect(notices(changeOn: 1))
    #expect(!notices(changeOn: 0))
  }

  @Test func waitsForTheScreenToAnswerOnlyWhatWasDone() {
    let pulse = Pulse([], front: { 0 }, stopped: { false })
    defer { pulse.end() }
    let waited = { (reacts: Bool, work: () -> Void) -> Double in
      work()
      let from = CACurrentMediaTime()
      #expect(pulse.settle(atMost: 1, reaction: 0.3) == reacts)
      return CACurrentMediaTime() - from
    }
    // A wait, a picture or a command that failed starts, but nothing is done.
    #expect(waited(true) { pulse.act() } < 0.1)
    #expect(waited(false) { pulse.act(); pulse.did() } >= 0.3)
    // One that follows something done doesn't hide that it was.
    #expect(waited(false) { pulse.act() } >= 0.3)
    // The next look starts afresh.
    #expect(waited(true) { pulse.rest(); pulse.act() } < 0.1)
  }

  @Test func aWaitAfterSomethingDoneStillCountsTheScreensAnswerToIt() {
    let pulse = Pulse([], front: { 0 }, stopped: { false })
    defer { pulse.end() }
    pulse.see(frame(100, 80), on: 0)
    pulse.act()
    pulse.did()
    pulse.see(at(CACurrentMediaTime(), frame(100, 80, paint: blink)), on: 0)
    pulse.act()
    let from = CACurrentMediaTime()
    #expect(pulse.settle(atMost: 1, reaction: 1))
    #expect(CACurrentMediaTime() - from < 0.3)
  }

  @Test func whatChangedWhileACommandWaitedForItsMomentIsNoAnswerToIt() {
    let pulse = Pulse([], front: { 0 }, stopped: { false })
    defer { pulse.end() }
    pulse.see(frame(100, 80), on: 0)
    pulse.act()
    pulse.see(at(CACurrentMediaTime(), frame(100, 80, paint: blink)), on: 0)
    Thread.sleep(forTimeInterval: 0.002)
    pulse.touch()
    pulse.did()
    #expect(!pulse.settle(atMost: 1, reaction: 0.2))
    // Its second key is part of the same command, so what the first one changed still counts.
    pulse.act()
    pulse.touch()
    pulse.see(at(CACurrentMediaTime(), frame(100, 80)), on: 0)
    Thread.sleep(forTimeInterval: 0.002)
    pulse.touch()
    pulse.did()
    #expect(pulse.settle(atMost: 1, reaction: 0.2))
  }

  @Test func ignoresWhatWasAlreadyMoving() {
    #expect(!notices(changeOn: 1, alreadyMoving: true))
  }
}
