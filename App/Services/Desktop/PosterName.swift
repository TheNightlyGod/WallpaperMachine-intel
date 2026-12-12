import CryptoKit
import Foundation

/// The file name of a desktop poster. A name never stands for different pixels, because
/// WallpaperAgent can cache an inactive Space's thumbnail by URL even after the file is
/// overwritten; identical originals and frames share one immutable file safely. The extension is
/// the encoder's: posters from before the switch to JPEG keep their .png names until pruned.
enum PosterName {
    /// `digest` is the hash of the frame, taken once per display rather than once per Space.
    static func make(display: String, original: DesktopPicture, digest: Data) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        hash.update(data: Data(display.utf8))
        hash.update(data: try encoder.encode(original))
        hash.update(data: digest)
        return "poster-" + hash.finalize().map { String(format: "%02x", $0) }.joined()
            + "." + DesktopPosterEncoder.fileExtension
    }
}
