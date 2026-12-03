import Foundation

/// Upper bounds on wall-clock time stretch on CI (`CI` is set by GitHub Actions): shared runners stall for seconds
/// at a time while the parallel tests run, which says nothing about the code under test.
let ciSlack = ProcessInfo.processInfo.environment["CI"] == nil ? 1 : 5
