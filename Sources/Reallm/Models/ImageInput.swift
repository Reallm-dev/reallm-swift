//
//  ImageInput.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

public enum ImageInput: Sendable, Equatable, Codable {
    case url(String)     // remote image URL
    case data(Data)      // local image bytes: JPEG, PNG, GIF, or WebP (photo picker, camera)

    private enum CodingKeys: String, CodingKey { case url, data }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let url = try container.decodeIfPresent(String.self, forKey: .url) {
            self = .url(url)
        } else {
            self = .data(try container.decode(Data.self, forKey: .data))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .url(let url): try container.encode(url, forKey: .url)
        case .data(let data): try container.encode(data, forKey: .data)
        }
    }
}

extension ImageInput {
    /// What goes in an `image_url` part: the URL, or the bytes as a `data:` URL.
    var wireURL: String {
        switch self {
        case .url(let url): url
        case .data(let data): Self.dataURL(for: data)
        }
    }

    /// A `data:` URL whose media type comes from the bytes themselves, so a PNG is sent as a PNG.
    static func dataURL(for data: Data) -> String {
        "data:\(mediaType(of: data));base64,\(data.base64EncodedString())"
    }

    static func mediaType(of data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.count >= 12, bytes[0..<4] == [0x52, 0x49, 0x46, 0x46], bytes[8..<12] == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        // JPEG, and the fallback for anything else.
        return "image/jpeg"
    }
}

#if canImport(UIKit)
import UIKit
extension ImageInput {
    public static func image(_ uiImage: UIImage, compressionQuality: CGFloat = 0.8) -> ImageInput {
        .data(uiImage.jpegData(compressionQuality: compressionQuality) ?? Data())
    }
}
#endif
