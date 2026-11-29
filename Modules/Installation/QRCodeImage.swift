import CoreImage
import SwiftUI

/// A QR code for a text (the install URL), rendered with an
/// integer scale factor so the modules stay crisp — never a
/// fractional scale, which blurs the code. No interpolation.
struct QRCodeImage: View {
    let text: String

    var body: some View {
        if let image = Self.makeImage(from: text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 220, height: 220)
                .accessibilityLabel(text)
        } else {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func makeImage(from text: String) -> UIImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, Int(220.0 / output.extent.width))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
