import CoreGraphics
import Foundation
import Testing
@testable import RDInput

@Suite struct PointerAccelerationTests {
    @Test func gainIsMonotonicBoundedAndSymmetric() {
        let curve = PointerAcceleration()
        var previous = curve.gain(speed: 0)
        #expect(previous > 0 && previous < 1)
        for speed in stride(from: 10.0, through: 20_000, by: 10) {
            let gain = curve.gain(speed: speed)
            #expect(gain >= previous)
            #expect(gain <= curve.maxGain)
            #expect(gain == curve.gain(speed: -speed))
            previous = gain
        }
        #expect(previous == curve.maxGain)
        #expect(curve.gain(speed: .nan) == curve.gain(speed: 0))
    }

    @Test func sensitivityScalesEverything() {
        let double = PointerAcceleration(sensitivity: 2)
        let single = PointerAcceleration()
        for speed in [0.0, 100, 400, 5000] {
            #expect(double.gain(speed: speed) == 2 * single.gain(speed: speed))
        }
    }

    @Test func speedIsSmoothedOverThreeSamples() {
        var smoother = SpeedSmoother()
        smoother.reset(time: 0)
        #expect(smoother.add(distance: 1, time: 0.01) == 100)
        #expect(abs(smoother.add(distance: 3, time: 0.02) - 200) < 0.001)
        #expect(abs(smoother.add(distance: 5, time: 0.03) - 300) < 0.001)
        // The first sample has dropped out.
        #expect(abs(smoother.add(distance: 7, time: 0.04) - 500) < 0.001)
        // A pause starts a new stroke.
        #expect(abs(smoother.add(distance: 1, time: 1) - 10) < 0.001)
    }
}

@Suite struct MomentumScrollerTests {
    private func pan(_ scroller: inout MomentumScroller, speed: Double, until end: Double = 0.2) {
        scroller.reset(time: 0)
        var time = 0.0
        while time < end - 0.0001 {
            time += 1.0 / 120
            scroller.track(dx: 0, dy: speed / 120, time: time)
        }
    }

    @Test func releaseVelocityComesFromTheLastTenthOfASecond() {
        var scroller = MomentumScroller()
        pan(&scroller, speed: 900)
        let velocity = scroller.velocity(at: 0.2)
        #expect(abs(velocity.dy - 900) < 30)
        #expect(velocity.dx == 0)
        // A finger that rested before lifting has no velocity.
        #expect(scroller.velocity(at: 0.4) == (0, 0))
    }

    @Test func decaysExponentiallyAndStops() {
        var scroller = MomentumScroller()
        pan(&scroller, speed: 1000)
        #expect(scroller.begin(time: 0.2) == true)
        var total = 0.0
        var steps: [Double] = []
        var time = 0.2
        while scroller.isActive, time < 20 {
            time += 1.0 / 60
            if let step = scroller.tick(time: time) {
                steps.append(step.dy)
                total += step.dy
            }
        }
        #expect(steps.count > 30)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 > $1 })
        // ln(20/1000) / ln(0.998) ≈ 1954 ms of coasting.
        #expect(abs((time - 0.2) - 1.954) < 0.1)
        // The whole coast is v0 · (1 − 20/1000) / −ln(0.998) per ms ≈ 490 pt.
        #expect(abs(total - 490) < 25)
        #expect(scroller.tick(time: time + 1) == nil)
    }

    @Test func slowReleaseDoesNotCoast() {
        var scroller = MomentumScroller()
        pan(&scroller, speed: 30)
        #expect(scroller.begin(time: 0.2) == false)
        #expect(!scroller.isActive)
    }

    @Test func stopEndsCoasting() {
        var scroller = MomentumScroller()
        pan(&scroller, speed: 1000)
        #expect(scroller.begin(time: 0.2) == true)
        #expect(scroller.tick(time: 0.25) != nil)
        scroller.stop()
        #expect(scroller.tick(time: 0.3) == nil)
    }
}

@Suite struct ClickCounterTests {
    @Test func countsUpWhenQuickAndClose() {
        var counter = ClickCounter()
        #expect(counter.click(at: CGPoint(x: 10, y: 10), time: 0) == 1)
        #expect(counter.click(at: CGPoint(x: 12, y: 11), time: 0.3) == 2)
        #expect(counter.click(at: CGPoint(x: 12, y: 11), time: 0.6) == 3)
        // Capped at three.
        #expect(counter.click(at: CGPoint(x: 12, y: 11), time: 0.9) == 3)
    }

    @Test func resetsWhenLateOrFarAway() {
        var counter = ClickCounter()
        _ = counter.click(at: .zero, time: 0)
        #expect(counter.click(at: .zero, time: 0.51) == 1)
        #expect(counter.click(at: CGPoint(x: 9, y: 0), time: 0.6) == 1)
        #expect(counter.click(at: CGPoint(x: 9, y: 0), time: 0.7) == 2)
        counter.reset()
        #expect(counter.click(at: CGPoint(x: 9, y: 0), time: 0.8) == 1)
    }

    @Test func intervalComesFromTheAgent() {
        var counter = ClickCounter()
        counter.interval = 0.2
        _ = counter.click(at: .zero, time: 0)
        #expect(counter.click(at: .zero, time: 0.3) == 1)
    }
}
