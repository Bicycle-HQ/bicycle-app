import AppKit
import SwiftUI

/// Gaze arrives in display coordinates; the router needs this view to convert to island frames.
struct CanvasScreenAnchor: NSViewRepresentable {
    let boardID: UUID
    let router: CameraRouter

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        router.register(canvasView: view, boardID: boardID)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        router.register(canvasView: nsView, boardID: boardID)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {}
}

/// A click stops tracking.
struct CameraOnIndicator: View {
    let router: CameraRouter

    var body: some View {
        if router.isTracking || router.isCalibrating {
            Button {
                router.stopTracking()
            } label: {
                Label(label, systemImage: "eye")
                    .font(Typography.label)
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, Space.xs)
                    .background(.thinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.green.opacity(0.7), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("The camera is on for eye scrolling. Frames stay on this Mac. Click to stop.")
        }
    }

    private var label: String {
        switch router.cameraStatus {
        case .inUseByAnotherApp: "Camera busy"
        case .denied: "Camera not allowed"
        case .paused: "Camera paused"
        default: router.isCalibrating ? "Calibrating" : "Camera on"
        }
    }
}
