import AppKit

struct AppsRunningFooterGeometry: Equatable {
    typealias Key = AppsRunningFooter.Key
    var scrollFrame: CGRect
    var documentFrame: CGRect
    var clipOriginX: CGFloat
    var buttonFrames: [Key: CGRect]

    func constrainedClipX(_ x: CGFloat) -> CGFloat {
        min(max(0, x), max(0, documentFrame.width - scrollFrame.width))
    }
}

struct AppsRunningFooterLayout {
    typealias Key = AppsRunningFooter.Key
    let bounds: CGRect
    let pitch: CGFloat = 46

    func geometry(for keys: [Key], preferredClipOriginX: CGFloat) -> AppsRunningFooterGeometry {
        let available = max(0, bounds.width - AppsCatalogGeometry(width: bounds.width).horizontal(108))
        let scrolling = keys.filter { $0 != .fileManager }
        let fixedWidth = keys.contains(.fileManager) ? min(pitch, available) : 0
        let scrollAvailable = available - fixedWidth
        let total = CGFloat(scrolling.count) * pitch
        let nextIconPreview: CGFloat = 28
        let width = total > scrollAvailable && scrollAvailable >= pitch + nextIconPreview
            ? floor((scrollAvailable - nextIconPreview) / pitch) * pitch + nextIconPreview
            : min(total, scrollAvailable)
        let left = (bounds.width - width - fixedWidth) / 2
        let scrollFrame = CGRect(x: left + fixedWidth, y: 6, width: width, height: 56)
        let documentFrame = CGRect(x: 0, y: 0, width: total, height: 56)
        var frames: [Key: CGRect] = [:]
        for (index, key) in scrolling.enumerated() {
            frames[key] = CGRect(x: CGFloat(index) * pitch, y: 0, width: pitch, height: 50)
        }
        if keys.contains(.fileManager) {
            frames[.fileManager] = CGRect(x: left, y: scrollFrame.minY, width: fixedWidth, height: 50)
        }
        var geometry = AppsRunningFooterGeometry(scrollFrame: scrollFrame, documentFrame: documentFrame,
            clipOriginX: 0, buttonFrames: frames)
        geometry.clipOriginX = geometry.constrainedClipX(preferredClipOriginX)
        return geometry
    }
}
