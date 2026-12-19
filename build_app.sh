#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Stow"
BUNDLE_ID="com.local.stow"
APP_VERSION="1.5.2"
BUILD_NUMBER="8"
APP_BUNDLE="${ROOT_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "==> [1/5] Building ${APP_NAME} (release)..."
cd "${ROOT_DIR}"
SWIFT_BUILD_ARGS=(-c release)
if [[ -n "${STOW_DISABLE_SANDBOX:-}" ]]; then
    SWIFT_BUILD_ARGS+=(--disable-sandbox)
fi
swift build "${SWIFT_BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [[ ! -f "${BIN_PATH}" ]]; then
    echo "Error: Release binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "==> [2/5] Assembling ${APP_NAME}.app bundle structure..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

echo "==> [3/5] Writing Info.plist..."
cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "==> [4/5] Generating AppIcon.icns..."
TMP_ICON_DIR="$(mktemp -d /tmp/stow-icon.XXXXXX)"
trap 'rm -rf "${TMP_ICON_DIR}"' EXIT

cat > "${TMP_ICON_DIR}/gen_icon.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments[1]
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

func renderPNGData(size: Int) -> Data? {
    guard let cg = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let s = CGFloat(size)
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Background gradient
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()
    let colors = [
        CGColor(colorSpace: colorSpace, components: [0.18, 0.23, 0.32, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.08, 0.10, 0.16, 1.0])!
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.minY),
            options: []
        )
    }
    cg.restoreGState()

    // Subtle border
    cg.saveGState()
    cg.addPath(bgPath)
    cg.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.16)
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.strokePath()
    cg.restoreGState()

    // Menu bar pill
    let barRect = CGRect(
        x: rect.minX + rect.width * 0.14,
        y: rect.midY - rect.height * 0.15,
        width: rect.width * 0.72,
        height: rect.height * 0.30
    )
    let barRadius = barRect.height * 0.45
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barRadius, cornerHeight: barRadius, transform: nil)
    cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.14)
    cg.addPath(barPath)
    cg.fillPath()

    // Left dots (hidden menu bar icons)
    let dotRadius = barRect.height * 0.16
    let dotY = barRect.midY
    cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.50)
    for i in 0..<2 {
        let dotX = barRect.minX + barRect.width * (0.20 + CGFloat(i) * 0.18)
        let dotRect = CGRect(x: dotX - dotRadius, y: dotY - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
        cg.fillEllipse(in: dotRect)
    }

    // Subtle separator line
    let divX = barRect.minX + barRect.width * 0.56
    let divW = max(1.5, s * 0.022)
    let divRect = CGRect(
        x: divX - divW / 2,
        y: barRect.minY + barRect.height * 0.22,
        width: divW,
        height: barRect.height * 0.56
    )
    let divPath = CGPath(roundedRect: divRect, cornerWidth: divW / 2, cornerHeight: divW / 2, transform: nil)
    cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.60)
    cg.addPath(divPath)
    cg.fillPath()

    // Right chevron
    cg.saveGState()
    cg.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.96)
    cg.setLineWidth(max(1.5, s * 0.045))
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    let chevX = barRect.minX + barRect.width * 0.74
    let chevH = barRect.height * 0.24
    let chevW = barRect.height * 0.18
    cg.move(to: CGPoint(x: chevX - chevW * 0.4, y: dotY + chevH))
    cg.addLine(to: CGPoint(x: chevX + chevW * 0.6, y: dotY))
    cg.addLine(to: CGPoint(x: chevX - chevW * 0.4, y: dotY - chevH))
    cg.strokePath()
    cg.restoreGState()

    guard let image = cg.makeImage() else { return nil }
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var body = Data()
var pngCache: [Int: Data] = [:]

for (osType, px) in entries {
    let png: Data
    if let cached = pngCache[px] {
        png = cached
    } else if let rendered = renderPNGData(size: px) {
        pngCache[px] = rendered
        png = rendered
    } else {
        continue
    }
    body.append(contentsOf: osType.utf8)
    appendUInt32BE(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outputPath))
SWIFT

swift "${TMP_ICON_DIR}/gen_icon.swift" "${RESOURCES_DIR}/AppIcon.icns"

echo "==> [5/5] Ad-hoc code signing ${APP_NAME}.app..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --verbose "${APP_BUNDLE}"

echo ""
echo "Build succeeded: ${APP_BUNDLE}"
