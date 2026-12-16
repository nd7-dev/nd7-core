import Darwin
import Foundation

/// Watches both the parent directory and `config.toml` itself so in-place edits
/// (`nano`, `echo >>`, `cat >`) and atomic save-and-rename writes (Vim, Neovim,
/// Zed) trigger live reload, debounced onto the main actor.
@MainActor
public final class AimConfigWatcher {
    public let configURL: URL
    private let debounceInterval: TimeInterval
    private let onChange: @MainActor () -> Void

    private nonisolated(unsafe) var directorySource: (any DispatchSourceFileSystemObject)?
    private nonisolated(unsafe) var fileSource: (any DispatchSourceFileSystemObject)?
    private var watchedFileIdentity: (dev: dev_t, ino: UInt64)?
    private nonisolated(unsafe) var debounceWork: DispatchWorkItem?

    public init(
        configURL: URL,
        debounceInterval: TimeInterval = 0.10,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.configURL = configURL
        self.debounceInterval = debounceInterval
        self.onChange = onChange
    }

    deinit {
        debounceWork?.cancel()
        fileSource?.cancel()
        directorySource?.cancel()
    }

    /// Starts watching the config file's parent directory and the config file
    /// itself (when present). Safe to call again after creating the directory.
    public func start() {
        stop()
        let directoryPath = configURL.deletingLastPathComponent().path
        let dirFD = open(directoryPath, O_EVTONLY)
        if dirFD >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename, .delete, .attrib, .extend, .link],
                queue: .main
            )
            source.setEventHandler { @Sendable [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.armFileSourceIfNeeded()
                    self.scheduleNotify()
                }
            }
            source.setCancelHandler { @Sendable in
                close(dirFD)
            }
            directorySource = source
            source.resume()
        }
        armFileSourceIfNeeded()
    }

    /// Stops watching and cancels any pending debounced reload.
    public func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        cancelFileSource()
        directorySource?.cancel()
        directorySource = nil
    }

    private func cancelFileSource() {
        fileSource?.cancel()
        fileSource = nil
        watchedFileIdentity = nil
    }

    private func armFileSourceIfNeeded(forceRearm: Bool = false) {
        let path = configURL.path
        var st = stat()
        guard stat(path, &st) == 0 else {
            cancelFileSource()
            return
        }
        let identity = (dev: st.st_dev, ino: st.st_ino)
        if !forceRearm,
           fileSource != nil,
           let current = watchedFileIdentity,
           current.dev == identity.dev,
           current.ino == identity.ino
        {
            return
        }

        cancelFileSource()
        let fileFD = open(path, O_EVTONLY)
        guard fileFD >= 0 else { return }

        var fdStat = stat()
        if fstat(fileFD, &fdStat) == 0 {
            watchedFileIdentity = (dev: fdStat.st_dev, ino: fdStat.st_ino)
        } else {
            watchedFileIdentity = identity
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .rename, .delete, .attrib, .extend, .link, .revoke],
            queue: .main
        )
        source.setEventHandler { @Sendable [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let flags = source?.data,
                   flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke)
                {
                    self.armFileSourceIfNeeded(forceRearm: true)
                }
                self.scheduleNotify()
            }
        }
        source.setCancelHandler { @Sendable in
            close(fileFD)
        }
        fileSource = source
        source.resume()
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
