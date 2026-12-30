import Foundation
import Vision
import CoreGraphics
import ImageIO

// ocr.swift <image.png> — Vision OCR, emits JSON lines:
// {"text": "...", "conf": 0.99, "x":..,"y":..,"w":..,"h":..} in *pixels*,
// top-left origin (flipped from Vision's bottom-left normalized coords).

guard CommandLine.arguments.count > 1 else { fatalError("usage: ocr image") }
let path = CommandLine.arguments[1]
guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fatalError("cannot read \(path)")
}
let W = CGFloat(img.width), H = CGFloat(img.height)

let req = VNRecognizeTextRequest()
req.recognitionLevel = .accurate
req.usesLanguageCorrection = true
let handler = VNImageRequestHandler(cgImage: img, options: [:])
try handler.perform([req])

var rows: [[String: Any]] = []
for obs in req.results ?? [] {
    guard let cand = obs.topCandidates(1).first else { continue }
    // boundingBox: normalized, origin bottom-left
    let bb = obs.boundingBox
    let x = bb.origin.x * W
    let y = (1 - bb.origin.y - bb.height) * H
    let w = bb.width * W
    let h = bb.height * H
    rows.append([
        "text": cand.string,
        "conf": cand.confidence,
        "x": x, "y": y, "w": w, "h": h,
    ])
}
let data = try JSONSerialization.data(withJSONObject: rows)
print(String(decoding: data, as: UTF8.self))
