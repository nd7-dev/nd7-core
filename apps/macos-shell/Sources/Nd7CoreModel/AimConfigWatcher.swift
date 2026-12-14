import Darwin
import Foundation

/// Watches the parent directory of `config.toml` so both in-place edits and
/// atomic save-and-rename writes (e.g. Vim, Neovim, Zed) trigger live reload,
/// debounced onto the main actor.
@MainActor
public final class AimConfigWatcher {
    public let configURL: URL
    private let debounceInterval: TimeInterval
    private let onChange: @MainActor () -> Void

    private var source: (any DispatchSourceFileSystemObject)?
    private var debounceWork: DispatchWorkItem?
    private let queue = DispatchQueue(label: "dev.nd7.aim.config.watch", qos: .utility)

    public init(
        configURL: URL,
        debounceInterval: TimeInterval = 0.10,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.configURL = configURL
        self.debounceInterval = debounceInterval
        self.onChange = onChange
    }

    /// Starts watching the config file's parent directory if it exists.
    /// Safe to call again after creating the directory.
    public func start() {
        stop()
        let directoryPath = configURL.deletingLastPathComponent().path
        let fd = open(directoryPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .attrib, .extend, .link],
            queue: queue
        )
        dispatchSource.setEventHandler { @Sendable [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.scheduleNotify()
                }
            }
        }
        dispatchSource.setCancelHandler { @Sendable in
            close(fd)
        }
        source = dispatchSource
        dispatchSource.resume()
    }

    /// Stops watching and cancels any pending debounced reload.
    public func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        source?.cancel()
        source = nil
    }

    private func scheduleNotify() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.onChange()
            }
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
