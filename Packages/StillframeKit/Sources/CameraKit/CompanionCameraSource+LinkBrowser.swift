import Foundation
import LinkTransport

extension CompanionCameraSource {
    /// A companion camera found by `browser`. Each (re)connection asks the browser for a fresh
    /// connection to the camera as last discovered. Discovery changes come in through
    /// `updateDiscovery(_:)` (`CameraSourceRegistry` does this); without them the source assumes
    /// the camera stays listed and keeps retrying.
    public convenience init(camera: DiscoveredCamera, browser: LinkBrowser) {
        self.init(camera: camera, timing: .standard) { camera in
            browser.connect(to: camera)
        }
    }
}
