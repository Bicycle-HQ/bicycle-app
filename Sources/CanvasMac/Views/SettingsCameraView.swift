import Perceive
import SwiftUI

struct CameraSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let router = model.cameraRouter
        SettingsPageScroll(page: .camera) {
            SettingsSection(
                title: "Eye scrolling",
                subtitle: "The camera sees where you look. Reading to the bottom of the focused island scrolls it; "
                    + "looking at a screen edge pans the board. Frames are processed on this Mac and never leave it."
            ) {
                SettingItem(label: "Eye scrolling", anchor: "eyeScrolling") {
                    Toggle("Scroll and pan with your eyes", isOn: Bindable(router).eyeScrollingEnabled)
                    Consequence("Off stops the camera. It acts only while Bicycle is the front "
                                + "window, and stops as soon as you look away.")
                }

                SettingItem(label: "Calibrate", anchor: "eyeScrollingCalibrate") {
                    HStack(spacing: Space.md) {
                        Button("Calibrate…") { router.calibrate() }
                            .disabled(!router.eyeScrollingEnabled || router.isCalibrating)
                        Button(router.isTracking ? "Stop tracking" : "Start tracking") { router.toggleTracking() }
                            .disabled(!router.eyeScrollingEnabled)
                    }
                    Consequence("Five dots twice, eyes then a quick head turn, about 20 seconds. Saved per display; tracking "
                                + "calibrates first on a display that has none.")
                    if let summary = router.calibrationSummary {
                        Consequence(summary)
                    }
                    if router.cameraStatus == .denied {
                        Consequence("Bicycle is not allowed to use the camera. Allow it in System Settings ▸ "
                                    + "Privacy & Security ▸ Camera.", warns: true)
                    }
                }
            }
            .id("camera")
        }
    }

}
