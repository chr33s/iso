// frame-decoder — host-side oracle for the macOS guest qualification
// (tests/macos-guest-qualify.py). Decodes the IsoVZProbe fixture's token and
// frame-counter barcodes from a captured PNG and finds the grid's magenta
// corner markers in the pixels. A separate process, so the runtime's own
// return values never vouch for themselves.
//
//   frame-decoder <png> --layout <fixture-state.json>
//
// Output is one JSON line on stdout; diagnostics go to stderr.

import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

func die(_ s: String) -> Never {
  FileHandle.standardError.write(Data(("frame-decoder: fatal: " + s + "\n").utf8))
  exit(2)
}

struct Arguments {
  let all: [String]
  var positional: [String] {
    var out: [String] = []
    var i = 1
    while i < all.count {
      if all[i].hasPrefix("--") {
        i += 2
      } else {
        out.append(all[i])
        i += 1
      }
    }
    return out
  }
  func value(_ name: String) -> String? {
    guard let i = all.firstIndex(of: name), i + 1 < all.count else { return nil }
    return all[i + 1]
  }
}

func jsonLine(_ o: Any) -> Data {
  guard JSONSerialization.isValidJSONObject(o),
    var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
  else { return Data("{\"unserializable\":true}\n".utf8) }
  d.append(0x0A)
  return d
}

/// Largest per-channel spread over a 64x40 downsample; ≤ 3 means a uniform (blank) frame.
func channelRange(_ image: CGImage) -> Int? {
  let w = 64
  let h = 40
  var px = [UInt8](repeating: 0, count: w * h * 4)
  let ok: Bool = px.withUnsafeMutableBytes { buf in
    guard
      let ctx = CGContext(
        data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return false }
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return true
  }
  guard ok else { return nil }
  var spread = 0
  for c in 0..<3 {
    var lo = 255
    var hi = 0
    for i in stride(from: c, to: px.count, by: 4) {
      lo = min(lo, Int(px[i]))
      hi = max(hi, Int(px[i]))
    }
    spread = max(spread, hi - lo)
  }
  return spread
}

/// `frame-decoder <png> --layout <fixture-state.json>`: decode what the host
/// actually observed. Runs as its own process, after capture, so the owner's
/// return values never vouch for themselves.
func analyzeFrame(_ args: Arguments) -> Never {
  guard let path = args.positional.first, let layoutPath = args.value("--layout"),
    let ld = FileManager.default.contents(atPath: layoutPath),
    let state = try? JSONSerialization.jsonObject(with: ld) as? [String: Any],
    let layout = state["layout"] as? [String: Any],
    let barcode = layout["barcode"] as? [String: Double],
    let screen = state["screen_px"] as? [String: Double]
  else { die("usage: frame-decoder <png> --layout <state.json>") }
  guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
    let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
  else {
    FileHandle.standardOutput.write(jsonLine(["ok": false, "error": "unreadable png"]))
    exit(1)
  }
  let w = image.width
  let h = image.height
  var px = [UInt8](repeating: 0, count: w * h * 4)
  px.withUnsafeMutableBytes { buf in
    let ctx = CGContext(
      data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
  }
  // Image pixels per guest screen pixel.
  // The layout comes from the guest: reject values that cannot describe this image.
  guard let bx = barcode["x"], let by = barcode["y"], let cell = barcode["cell"],
    let sw = screen["w"], let shh = screen["h"],
    [bx, by, cell, sw, shh].allSatisfy({ $0.isFinite && $0 >= 0 && $0 < 100_000 }), sw >= 1,
    shh >= 1,
    cell >= 1, bx + 9 * cell <= sw, by + 5 * cell <= shh
  else {
    FileHandle.standardOutput.write(jsonLine(["ok": false, "error": "invalid layout"]))
    exit(1)
  }
  let sx = Double(w) / sw
  let sy = Double(h) / shh

  func pixel(_ x: Int, _ y: Int) -> [Int] {
    let cx = max(0, min(w - 1, x))
    let cy = max(0, min(h - 1, y))
    let o = (cy * w + cx) * 4
    return [Int(px[o]), Int(px[o + 1]), Int(px[o + 2])]
  }
  func sample(_ gx: Double, _ gy: Double) -> [Int] {
    let x = Int(gx * sx)
    let y = Int(gy * sy)
    var vals: [[Int]] = []
    for dx in [-3, 0, 3] { for dy in [-3, 0, 3] { vals.append(pixel(x + dx, y + dy)) } }
    return (0..<3).map { k in vals.map { $0[k] }.sorted()[4] }
  }
  func dist(_ a: [Int], _ b: [Int]) -> Double {
    Double(zip(a, b).map { ($0 - $1) * ($0 - $1) }.reduce(0, +)).squareRoot()
  }

  func at(_ col: Double, _ row: Double) -> [Int] { sample(bx + col * cell, by + row * cell) }
  let calib = (0..<4).map { at(Double($0) + 0.5, 0.5) }
  var spread = Double.infinity
  for i in 0..<4 { for j in (i + 1)..<4 { spread = min(spread, dist(calib[i], calib[j])) } }
  func decode(colOffset: Int) -> (UInt32, Double) {
    var v: UInt32 = 0
    var margin = Double.infinity
    for i in 0..<16 {
      let c = at(Double(colOffset + i % 4) + 0.5, Double(i / 4) + 1.5)
      let d = calib.enumerated().map { (dist(c, $0.element), $0.offset) }.sorted { $0.0 < $1.0 }
      margin = min(margin, d[1].0 - d[0].0)
      v = (v << 2) | UInt32(d[0].1)
    }
    return (v, margin)
  }
  let (tok, tokMargin) = decode(colOffset: 0)
  let (counter, ctrMargin) = decode(colOffset: 5)

  var mags: [(Double, Double)] = []
  for y in stride(from: 0, to: h, by: 1) {
    for x in stride(from: 0, to: w, by: 1) {
      let o = (y * w + x) * 4
      if px[o] > 200 && px[o + 1] < 70 && px[o + 2] > 200 {
        mags.append((Double(x) / sx, Double(y) / sy))
      }
    }
  }
  var corners: [String: [Double]] = [:]
  if !mags.isEmpty {
    let minX = mags.map(\.0).min()!
    let maxX = mags.map(\.0).max()!
    let minY = mags.map(\.1).min()!
    let maxY = mags.map(\.1).max()!
    let cx = (minX + maxX) / 2
    let cy = (minY + maxY) / 2
    for (name, f) in [
      ("tl", { (p: (Double, Double)) in p.0 < cx && p.1 < cy }),
      ("tr", { p in p.0 >= cx && p.1 < cy }),
      ("bl", { p in p.0 < cx && p.1 >= cy }), ("br", { p in p.0 >= cx && p.1 >= cy }),
    ] {
      let q = mags.filter(f)
      if !q.isEmpty {
        corners[name] = [
          q.map(\.0).reduce(0, +) / Double(q.count), q.map(\.1).reduce(0, +) / Double(q.count),
        ]
      }
    }
  }
  var gridObserved: Any = NSNull()
  if let tl = corners["tl"], let br = corners["br"], corners.count == 4 {
    gridObserved = ["x": tl[0], "y": tl[1], "w": br[0] - tl[0], "h": br[1] - tl[1]]
  }
  let digest = SHA256.hash(data: Data(px)).map { String(format: "%02x", $0) }.joined()
  let out: [String: Any] = [
    "ok": true, "image": [w, h], "scale": [sx, sy], "token": String(format: "%08x", tok),
    "token_margin": tokMargin, "counter": Int(counter), "counter_margin": ctrMargin,
    "calibration_spread": spread, "calibration": calib, "grid_observed": gridObserved,
    "marker_pixels": mags.count, "channel_range": channelRange(image) ?? NSNull(),
    "pixel_sha256": digest,
  ]
  FileHandle.standardOutput.write(jsonLine(out))
  exit(0)
}

analyzeFrame(Arguments(all: CommandLine.arguments))
