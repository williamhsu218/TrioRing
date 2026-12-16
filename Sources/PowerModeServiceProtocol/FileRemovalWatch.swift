import Darwin
import Dispatch

/// Calls back once a file that exists now is deleted.
public final class FileRemovalWatch: Sendable {
    private let source: any DispatchSourceFileSystemObject

    /// Nil when the file is already gone.
    public init?(path: String, queue: DispatchQueue, onRemoval: @escaping @Sendable () -> Void) {
        let file = open(path, O_EVTONLY | O_CLOEXEC)
        guard file >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: .delete, queue: queue)
        source.setEventHandler(handler: onRemoval)
        source.setCancelHandler { close(file) }
        source.activate()
    }

    deinit { source.cancel() }
}
