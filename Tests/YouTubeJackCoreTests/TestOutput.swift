import Foundation
import os

/// Collect callbacks from the pipe reader without sharing mutable test locals.
final class TestOutput<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { lock = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { lock.withLock { $0 } }
    func set(_ value: Value) { lock.withLock { $0 = value } }
    func append<Element: Sendable>(_ element: Element) where Value == [Element] { lock.withLock { $0.append(element) } }
}

func installTestFFmpeg(in directory: URL) throws {
    try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("ffmpeg"),
                                                withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
}
