import Foundation

/// The Metal Shading Language source, bundled for compilation at run time.
public enum ShaderSource {
    public static func text() throws -> String {
        let url = Bundle.module.bundleURL.appendingPathComponent("Shaders/AudioDSP.metal")
        let resource = Bundle.module.resourceURL?.appendingPathComponent("Shaders/AudioDSP.metal")
        guard let found = [resource, url].compactMap({ $0 }).first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try String(contentsOf: found, encoding: .utf8)
    }
}
