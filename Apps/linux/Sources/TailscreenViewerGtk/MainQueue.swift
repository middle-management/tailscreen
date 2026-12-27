import CGtkVideo

/// Run main-actor work as soon as it is queued. swift-cross-ui looks for it only
/// about every 50 ms, so a viewer took in packets, and asked for lost ones, in
/// bursts that far apart.
@MainActor
public func serveMainQueuePromptly() {
    cgtkvideo_serve_main_queue()
}
