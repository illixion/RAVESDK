import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Wire contract for Stash albums and pictures, shared by the Apple and Quest clients.
public enum StashPhotoGraphQL {
    public static func request(server: URL, apiKey: String?, query: String,
                               variables: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: server.appendingPathComponent("graphql"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            let header = apiKey.lowercased().hasPrefix("bearer ") ? "Authorization" : "ApiKey"
            request.setValue(apiKey, forHTTPHeaderField: header)
        }
        var body: [String: Any] = ["query": query]
        if let variables { body["variables"] = variables }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public static func pageFilter(page: Int, size: Int, query: String?, albums: Bool = false) -> [String: Any] {
        var filter: [String: Any] = [
            "page": page, "per_page": size,
            "sort": albums ? "title" : "created_at", "direction": albums ? "ASC" : "DESC"
        ]
        if let query, !query.isEmpty { filter["q"] = query }
        return filter
    }

    public static func galleryCriterion(ids: [String], modifier: String = "INCLUDES") -> [String: Any] {
        ["value": ids, "modifier": modifier]
    }

    public static let images = """
    query FindImages($filter: FindFilterType, $image_filter: ImageFilterType, $ids: [ID!]) {
        findImages(filter: $filter, image_filter: $image_filter, ids: $ids) {
            count
            images {
                id
                title
                date
                created_at
                rating100
                o_counter
                paths {
                    thumbnail
                    image
                }
                files {
                    width
                    height
                }
                visual_files {
                    __typename
                    ... on ImageFile {
                        path
                    }
                    ... on VideoFile {
                        path
                    }
                }
            }
        }
    }
    """

    public static let image = """
    query FindImage($id: ID!) {
        findImage(id: $id) {
            id
            title
            rating100
            o_counter
            paths {
                thumbnail
                image
            }
            files {
                width
                height
            }
            visual_files {
                __typename
                ... on ImageFile {
                    path
                }
                ... on VideoFile {
                    path
                }
            }
        }
    }
    """

    public static let galleries = """
    query FindGalleries($filter: FindFilterType) {
        findGalleries(filter: $filter) {
            count
            galleries {
                id
                title
                folder {
                    path
                }
                files {
                    path
                }
                image_count
                cover {
                    paths {
                        thumbnail
                    }
                }
            }
        }
    }
    """

    public struct FindImagesResponse: Codable, Sendable {
        public let findImages: FindImagesResult
    }

    public struct FindImagesResult: Codable, Sendable {
        public let count: Int
        public let images: [StashImage]
    }

    public struct StashImage: Codable, Sendable {
        public let id: String
        public let title: String?
        /// The picture's own date (`yyyy-MM-dd`), and when Stash added it.
        public let date: String?
        public let created_at: String?
        public let rating100: Int?
        public let o_counter: Int?
        public let paths: StashImagePaths
        public let files: [StashImageFile]?
        public let visual_files: [StashVisualFile]?
    }

    public struct StashImagePaths: Codable, Sendable {
        public let thumbnail: String?
        public let image: String?
    }

    public struct StashImageFile: Codable, Sendable {
        public let width: Int?
        public let height: Int?
    }

    public struct StashVisualFile: Codable, Sendable {
        public let typename: String?
        public let path: String?

        enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case path
        }
    }

    public struct FindImageByIDResponse: Codable, Sendable {
        public let findImage: StashImage?
    }

    public struct FindGalleriesResponse: Codable, Sendable {
        public let findGalleries: FindGalleriesResult
    }

    public struct FindGalleriesResult: Codable, Sendable {
        public let count: Int
        public let galleries: [StashGallery]
    }

    public struct StashGallery: Codable, Sendable {
        public let id: String
        public let title: String?
        public let folder: StashGalleryFolder?
        public let files: [StashGalleryFile]?
        /// Optional despite being non-null in the schema, so an older server
        /// that omits it decodes rather than failing the whole query.
        public let image_count: Int?
        public let cover: StashGalleryCover?

        /// The name to show for a gallery.
        ///
        /// Stash galleries frequently have no title — a folder-based gallery
        /// carries its identity in the path — so the name is derived, in
        /// descending order of how much the user would recognise it: the title,
        /// the folder's own name, the directory containing the first file, and
        /// finally the id, which at least identifies it uniquely.
        ///
        /// Lives on the model because both the filter autocomplete and the
        /// Albums browser need it and had no business each deriving it.
        public var displayName: String {
            if let title, !title.isEmpty {
                return title
            }
            if let lastComponent = folder?.path.components(separatedBy: "/").last,
               !lastComponent.isEmpty {
                return lastComponent
            }
            if let firstFile = files?.first {
                let components = firstFile.path.components(separatedBy: "/")
                if components.count >= 2 {
                    return components[components.count - 2]
                }
                if let fileName = components.last, !fileName.isEmpty {
                    return fileName
                }
            }
            return "Gallery \(id)"
        }
    }

    public struct StashGalleryFolder: Codable, Sendable {
        public let path: String
    }

    public struct StashGalleryFile: Codable, Sendable {
        public let path: String
    }

    public struct StashGalleryCover: Codable, Sendable {
        public let paths: StashGalleryCoverPaths?
    }

    public struct StashGalleryCoverPaths: Codable, Sendable {
        public let thumbnail: String?
    }
}
