//
//  EditMath.swift
//  VideoClipper
//
//  Pure geometry shared by the exporter, the preview composition, and the crop UI.
//  Crop rects are normalized (0…1) in the displayed, post-rotation video with a
//  top-left origin — the same coordinate space AVMutableVideoComposition renders in.
//

import CoreGraphics

nonisolated enum EditMath {
    static let identityCrop = CGRect(x: 0, y: 0, width: 1, height: 1)

    static func isIdentityCrop(_ crop: CGRect) -> Bool {
        crop.minX <= 0.001 && crop.minY <= 0.001 && crop.width >= 0.999 && crop.height >= 0.999
    }

    /// Layer transform (source orientation + user rotation) and the resulting render size,
    /// normalized so the rotated content sits in positive coordinates.
    static func rotation(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        quarters: Int
    ) -> (transform: CGAffineTransform, renderSize: CGSize) {
        let angle = CGFloat(quarters) * (.pi / 2)
        var transform = preferredTransform.concatenating(CGAffineTransform(rotationAngle: angle))
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform)
        transform = transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let renderSize = CGSize(width: abs(bounds.width), height: abs(bounds.height))
        return (transform, renderSize)
    }

    /// Applies a normalized crop to a rotated render: shifts the cropped region to the origin
    /// and shrinks the render to the crop's size (rounded to even dimensions for the encoder).
    static func applyCrop(
        _ crop: CGRect,
        transform: CGAffineTransform,
        renderSize: CGSize
    ) -> (transform: CGAffineTransform, renderSize: CGSize) {
        let cropX = crop.minX * renderSize.width
        let cropY = crop.minY * renderSize.height
        let shifted = transform.concatenating(CGAffineTransform(translationX: -cropX, y: -cropY))
        let evenWidth = max(2, (crop.width * renderSize.width / 2).rounded() * 2)
        let evenHeight = max(2, (crop.height * renderSize.height / 2).rounded() * 2)
        return (shifted, CGSize(width: evenWidth, height: evenHeight))
    }

    /// Scales a render so its shorter edge equals `shortEdge` (rounded to even pixels).
    /// When `lockedAspect` (w/h) is provided, snaps the longer edge directly to the exact
    /// preset ratio (e.g. 9:19 at 1080 → exact 1080×2280 instead of 1080×2282).
    static func scale(
        transform: CGAffineTransform,
        renderSize: CGSize,
        toShortEdge shortEdge: CGFloat,
        lockedAspect: CGFloat? = nil
    ) -> (transform: CGAffineTransform, renderSize: CGSize) {
        let currentShort = min(renderSize.width, renderSize.height)
        guard currentShort > 0, shortEdge > 0 else { return (transform, renderSize) }

        let targetW: CGFloat
        let targetH: CGFloat
        if let aspect = lockedAspect, aspect > 0 {
            if aspect <= 1 {
                targetW = max(2, (shortEdge / 2).rounded() * 2)
                targetH = max(2, (shortEdge / aspect / 2).rounded() * 2)
            } else {
                targetH = max(2, (shortEdge / 2).rounded() * 2)
                targetW = max(2, (shortEdge * aspect / 2).rounded() * 2)
            }
        } else {
            let factor = shortEdge / currentShort
            targetW = max(2, (renderSize.width * factor / 2).rounded() * 2)
            targetH = max(2, (renderSize.height * factor / 2).rounded() * 2)
        }
        let scaled = transform.concatenating(CGAffineTransform(
            scaleX: targetW / renderSize.width,
            y: targetH / renderSize.height
        ))
        return (scaled, CGSize(width: targetW, height: targetH))
    }

    /// Applies a per-layer spatial zoom centered on `center` (normalized 0…1 within
    /// `renderSize`) while clamping the pan so zoomed edges never expose black bars.
    static func applyZoom(
        _ zoom: CGFloat,
        center: CGPoint,
        to transform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let clampedZoom = max(1.0, zoom)
        guard clampedZoom > 1.001, renderSize.width > 0, renderSize.height > 0 else {
            return transform
        }
        let halfW = 0.5 / clampedZoom
        let halfH = 0.5 / clampedZoom
        let cx = min(max(center.x, halfW), 1.0 - halfW)
        let cy = min(max(center.y, halfH), 1.0 - halfH)
        let cropOriginX = (cx - halfW) * renderSize.width
        let cropOriginY = (cy - halfH) * renderSize.height
        return transform
            .concatenating(CGAffineTransform(translationX: -cropOriginX, y: -cropOriginY))
            .concatenating(CGAffineTransform(scaleX: clampedZoom, y: clampedZoom))
    }

    /// Maps a segment's normalized crop rect (in the **rotated full source** space) into
    /// `renderSize` (aspect-fill: fills the output frame cleanly with zero black bars,
    /// preserving the output aspect ratio across the entire exported video).
    static func applySourceCrop(
        _ sourceCrop: CGRect,
        to baseTransform: CGAffineTransform,
        sourceSize: CGSize,
        outputSize: CGSize
    ) -> CGAffineTransform {
        guard sourceSize.width > 0, sourceSize.height > 0,
              outputSize.width > 0, outputSize.height > 0 else {
            return baseTransform
        }
        let cropRect = CGRect(
            x: sourceCrop.minX * sourceSize.width,
            y: sourceCrop.minY * sourceSize.height,
            width: max(2, sourceCrop.width * sourceSize.width),
            height: max(2, sourceCrop.height * sourceSize.height)
        )
        let scale = max(outputSize.width / cropRect.width, outputSize.height / cropRect.height)
        let scaledW = cropRect.width * scale
        let scaledH = cropRect.height * scale
        let offsetX = (outputSize.width - scaledW) / 2
        let offsetY = (outputSize.height - scaledH) / 2
        return baseTransform
            .concatenating(CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))
    }

    /// Computes even pixel output dimensions for a given base size, crop, and optional short-edge target.
    static func outputDimensions(
        baseSize: CGSize,
        rotationQuarters: Int,
        cropRect: CGRect,
        shortEdge: CGFloat?,
        lockedAspect: CGFloat? = nil
    ) -> CGSize {
        guard baseSize.width > 0, baseSize.height > 0 else { return .zero }
        let quarters = ((rotationQuarters % 4) + 4) % 4
        let rotated = quarters % 2 == 0 ? baseSize : CGSize(width: baseSize.height, height: baseSize.width)
        var out = CGSize(
            width: max(2, (cropRect.width * rotated.width / 2).rounded() * 2),
            height: max(2, (cropRect.height * rotated.height / 2).rounded() * 2)
        )
        if let shortEdge {
            out = scale(
                transform: .identity, renderSize: out,
                toShortEdge: shortEdge, lockedAspect: lockedAspect
            ).renderSize
        }
        return out
    }

    /// Rotate a normalized crop rect by the same +90° clockwise step as the Rotate button, so a
    /// pending crop tracks the content through a rotation instead of being wiped. Point map for
    /// +90° CW (origin top-left, y down): (x,y) → (1−y, x); a rect's width/height swap.
    static func rotatedCrop(_ crop: CGRect) -> CGRect {
        CGRect(x: 1 - crop.minY - crop.height, y: crop.minX, width: crop.height, height: crop.width)
    }

    /// Largest centered rect of `aspect` (w/h) that fits in `size`.
    static func fit(aspect: CGFloat, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else { return .zero }
        let containerAspect = size.width / size.height
        var w = size.width, h = size.height
        if aspect > containerAspect { h = w / aspect } else { w = h * aspect }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }
}
