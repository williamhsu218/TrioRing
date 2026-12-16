import CoreAudio
import Foundation
import os

/// One CoreAudio property subscription, removed when this object goes away.
///
/// Swift wraps a closure in a new block for every call, so `AudioObjectRemovePropertyListenerBlock`
/// never finds the block that was added. CoreAudio matches a C function and its context reliably.
final class AudioPropertyListener {
    private struct Target: Sendable {
        let queue: DispatchQueue
        let handler: @Sendable () -> Void
    }

    private struct Registry: Sendable {
        var next = 1
        var targets: [Int: Target] = [:]
    }

    private static let registry = OSAllocatedUnfairLock(initialState: Registry())

    // The context is a number, not a pointer. CoreAudio may still be calling while a listener is removed.
    private static let notify: AudioObjectPropertyListenerProc = { _, _, _, context in
        let id = Int(bitPattern: context)
        if let target = AudioPropertyListener.registry.withLock({ $0.targets[id] }) {
            target.queue.async(execute: target.handler)
        }
        return noErr
    }

    private let object: AudioObjectID
    private let address: AudioObjectPropertyAddress
    private let id: Int

    /// Nil when the object does not have this property.
    init?(_ address: AudioObjectPropertyAddress, on object: AudioObjectID, queue: DispatchQueue,
          handler: @escaping @Sendable () -> Void) {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return nil }
        let id = Self.registry.withLock { registry in
            defer { registry.next += 1 }
            registry.targets[registry.next] = Target(queue: queue, handler: handler)
            return registry.next
        }
        guard AudioObjectAddPropertyListener(object, &address, Self.notify, UnsafeMutableRawPointer(bitPattern: id)) == noErr else {
            Self.registry.withLock { $0.targets[id] = nil }
            return nil
        }
        self.object = object
        self.address = address
        self.id = id
    }

    deinit {
        var address = address
        AudioObjectRemovePropertyListener(object, &address, Self.notify, UnsafeMutableRawPointer(bitPattern: id))
        Self.registry.withLock { [id] in $0.targets[id] = nil }
    }
}
