import Darwin
import Foundation

/// Distributed notification channel used to ping an already-running VelaShot instance.
public enum VelaShotInstanceNotification {
    public static let activate = Notification.Name("app.velacloud.velashot.activateInstance")
}

/// Hardened POSIX `flock` single-instance lock (`O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW`, `0o600`,
/// `fstat` regular-file + `geteuid()` ownership verification, and bounded `5 × 100ms` retry on
/// `EWOULDBLOCK` to absorb tight self-update relaunch races).
public final class SingleInstanceLock: @unchecked Sendable {
    /// Structured outcome of attempting to acquire the single-instance process lock.
    public enum AcquireResult: Equatable, Sendable {
        case acquired
        case alreadyRunning
        case failed(Int32)
    }

    private static let maxRetryAttempts = 5
    private static let retryIntervalMicroseconds: useconds_t = 100_000

    private let lock = NSLock()
    private let lockDirectoryURL: URL
    private let lockFileName: String
    private var fileDescriptor: Int32 = -1

    public init(
        directoryURL: URL? = nil,
        fileName: String = "velashot.lock"
    ) {
        if let directoryURL {
            self.lockDirectoryURL = directoryURL
        } else {
            let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.lockDirectoryURL = baseDir.appendingPathComponent("VelaShot", isDirectory: true)
        }
        self.lockFileName = fileName
    }

    deinit {
        release()
    }

    public var isAcquired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileDescriptor >= 0
    }

    /// Attempts to acquire the exclusive non-blocking process lock.
    /// Returns `.acquired` if this process now owns the lock, `.alreadyRunning` if another live
    /// instance owns it, or `.failed(errno)` if directory creation, file open, ownership validation,
    /// or `flock` failed unexpectedly.
    @discardableResult
    public func acquire() -> AcquireResult {
        lock.lock()
        defer { lock.unlock() }

        if fileDescriptor >= 0 {
            return .acquired
        }

        do {
            try FileManager.default.createDirectory(
                at: lockDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            let err = errno != 0 ? errno : EIO
            return .failed(err)
        }

        let lockPath = lockDirectoryURL.appendingPathComponent(lockFileName, isDirectory: false).path
        let openFlags = O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW
        let fd = open(lockPath, openFlags, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let err = errno != 0 ? errno : EIO
            return .failed(err)
        }

        // Fail closed against symlinks, FIFOs, or files owned by another user.
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno != 0 ? errno : EIO
            close(fd)
            return .failed(err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid()
        else {
            close(fd)
            return .failed(EPERM)
        }

        var retryCount = 0
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                fileDescriptor = fd
                writeCurrentPID(to: fd)
                return .acquired
            }

            let err = errno
            if err == EINTR {
                continue
            }
            if err == EWOULDBLOCK || err == EAGAIN {
                if retryCount < Self.maxRetryAttempts {
                    retryCount += 1
                    usleep(Self.retryIntervalMicroseconds)
                    continue
                }
                close(fd)
                return .alreadyRunning
            }

            close(fd)
            return .failed(err != 0 ? err : EIO)
        }
    }

    /// Idempotently releases the POSIX lock and closes the file descriptor.
    public func release() {
        lock.lock()
        defer { lock.unlock() }

        guard fileDescriptor >= 0 else { return }
        _ = flock(fileDescriptor, LOCK_UN)
        _ = close(fileDescriptor)
        fileDescriptor = -1
    }

    private func writeCurrentPID(to fd: Int32) {
        let pidString = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        pidString.withCString { ptr in
            let len = strlen(ptr)
            if len > 0 {
                _ = write(fd, ptr, len)
            }
        }
    }
}
