import CoreAudio

/// A failed API call retains ownership. Retry only resources whose release has
/// not been acknowledged; a second call must never turn failure into success.
struct AudioResourceTeardown {
    private(set) var ioReleased = false
    private var aggregateReleased = false
    private var tapReleased = false

    mutating func run(stop: () -> OSStatus, destroyIO: () -> OSStatus,
                      destroyAggregate: () -> OSStatus, destroyTap: () -> OSStatus)
        -> SystemAudioCaptureTeardownOutcome {
        if ioReleased && aggregateReleased && tapReleased { return .notNeeded }
        func accepted(_ status: OSStatus) -> Bool {
            status == noErr || status == kAudioHardwareBadObjectError
        }
        if !ioReleased {
            _ = stop()
            let status = destroyIO()
            guard accepted(status) else { return .failed("io=\(status)") }
            ioReleased = true
        }
        if !aggregateReleased {
            let status = destroyAggregate()
            guard accepted(status) else { return .failed("aggregate=\(status)") }
            aggregateReleased = true
        }
        if !tapReleased {
            let status = destroyTap()
            guard accepted(status) else { return .failed("tap=\(status)") }
            tapReleased = true
        }
        return .stopped
    }
}
