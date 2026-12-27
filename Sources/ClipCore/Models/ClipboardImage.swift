import Foundation

package enum ClipboardImage {
    // 顺序决定多格式复制时优先使用的图片，有效 PNG 可替代冗余 TIFF。
    package static let formats: [(uti: String, name: String, ext: String)] = [
        ("public.png", "PNG", "png"),
        ("public.jpeg", "JPEG", "jpg"),
        ("org.webmproject.webp", "WebP", "webp"),
        ("public.webp", "WebP", "webp"),
        ("public.heic", "HEIC", "heic"),
        ("public.heif", "HEIF", "heif"),
        ("com.compuserve.gif", "GIF", "gif"),
        ("com.microsoft.bmp", "BMP", "bmp"),
        ("public.avif", "AVIF", "avif"),
        ("public.jpeg-2000", "JP2", "jp2"),
        ("com.apple.icns", "ICNS", "icns"),
        ("com.microsoft.ico", "ICO", "ico"),
        ("public.tiff", "TIFF", "tiff")
    ]
    package static let utis = formats.map(\.uti)

    package static func isImageFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "jpeg" || ext == "tif" || formats.contains { $0.ext == ext }
    }
}
