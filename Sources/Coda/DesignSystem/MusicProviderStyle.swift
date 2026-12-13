import SwiftUI

extension MusicProvider {
    /// Four related tones from the platform's icon, for its generated mix covers.
    var palette: [Color] {
        descriptor.palette.map { value in
            Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
        }
    }
}
