#if canImport(Metal)
import Metal

extension MTLDevice {
    /// The highest Apple GPU family, and whether this is a virtual machine's GPU.
    var familySummary: String {
        let families: [(MTLGPUFamily, String)] = [
            (.apple9, "Apple9"), (.apple8, "Apple8"), (.apple7, "Apple7"), (.apple6, "Apple6"), (.apple5, "Apple5"),
        ]
        let family = families.first { supportsFamily($0.0) }?.1 ?? "older family"
        return name.localizedCaseInsensitiveContains("paravirtual") ? "\(family), virtual machine GPU" : family
    }
}
#endif
