import SwiftUI
import XCTest
@testable import Pinemeter

/// `ImageRenderer` needs no window, so these run on the CI lane where the
/// pixel snapshots skip. They cover what the ring draws; no window means no
/// real keyboard focus, so moving focus with Tab is not covered here.
@MainActor
final class BrokerFocusRingTests: XCTestCase {
    private static let scale: CGFloat = 2
    private static let margin: CGFloat = 8

    private struct Bitmap: Equatable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme) throws -> Bitmap {
        let renderer = ImageRenderer(
            content: view
                .padding(Self.margin)
                .background(scheme == .dark ? Color(white: 0.12) : Color.white)
                .environment(\.colorScheme, scheme)
        )
        renderer.scale = Self.scale
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        XCTAssertTrue(drawn)
        return Bitmap(width: image.width, height: image.height, pixels: pixels)
    }

    private var chip: BrokerChip { BrokerChip(text: "12 models", systemImage: "chevron.down") }

    func test_focusedRingSurroundsTheLabelInLightAndDark() throws {
        for scheme in [ColorScheme.light, .dark] {
            let resting = try render(chip.overlay { BrokerFocusRing(isFocused: false) }, scheme: scheme)
            let focused = try render(chip.overlay { BrokerFocusRing(isFocused: true) }, scheme: scheme)
            XCTAssertEqual(focused.width, resting.width, "the ring must not move the layout")
            XCTAssertEqual(focused.height, resting.height, "the ring must not move the layout")

            // Pixels that differ clearly, not by antialiasing.
            var xs: [Int] = [], ys: [Int] = []
            for y in 0..<resting.height {
                for x in 0..<resting.width {
                    let i = (y * resting.width + x) * 4
                    let change = (0..<3).map { abs(Int(focused.pixels[i + $0]) - Int(resting.pixels[i + $0])) }.max() ?? 0
                    if change > 64 { xs.append(x); ys.append(y) }
                }
            }
            // The ring's outer edge is `outset` beyond the label on every side.
            let inset = Double((Self.margin - BrokerFocusRing.outset) * Self.scale)
            let left = try XCTUnwrap(xs.min()), right = try XCTUnwrap(xs.max())
            let top = try XCTUnwrap(ys.min()), bottom = try XCTUnwrap(ys.max())
            XCTAssertEqual(Double(left), inset, accuracy: 2, "\(scheme) left")
            XCTAssertEqual(Double(top), inset, accuracy: 2, "\(scheme) top")
            XCTAssertEqual(Double(resting.width - 1 - right), inset, accuracy: 2, "\(scheme) right")
            XCTAssertEqual(Double(resting.height - 1 - bottom), inset, accuracy: 2, "\(scheme) bottom")
        }
    }

    func test_withoutFocusTheButtonLooksLikeThePlainStyle() throws {
        for scheme in [ColorScheme.light, .dark] {
            let plain = try render(Button {} label: { chip }.buttonStyle(.plain), scheme: scheme)
            let shared = try render(Button {} label: { chip }.brokerPlainButtonStyle(), scheme: scheme)
            // Not `XCTAssertEqual`: a failure would print every pixel.
            XCTAssertTrue(shared == plain, "\(scheme)")
            XCTAssertGreaterThan(Set(plain.pixels).count, 2, "the comparison must not be of blank images")
        }
    }
}
