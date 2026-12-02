import Foundation

public enum BrandResources {
    public static var directory: URL? {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.resourceURL?.appending(path: "Artwork")
        }
        return Bundle.module.resourceURL?.appending(path: "Artwork")
    }
}
