import Foundation

enum Zipline {
    struct UploadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Uploaded {
        let url: String
        /// File id on the server (v4 only; v3 returns just URLs).
        let id: String?
    }

    private static func baseURL(_ server: String) -> String {
        var base = server
        while base.hasSuffix("/") { base.removeLast() }
        if !base.contains("://") { base = "https://" + base }
        return base
    }

    /// Uploads a file to Zipline's /api/upload and returns the public URL (handles v3 and v4 responses).
    static func upload(file: URL, server: String, token: String) async throws -> Uploaded {
        let base = baseURL(server)
        guard let endpoint = URL(string: base + "/api/upload") else {
            throw UploadError(message: "Invalid server URL")
        }

        let boundary = "Snapper-\(UUID().uuidString)"
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue(token, forHTTPHeaderField: "authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let mime: String
        switch file.pathExtension.lowercased() {
        case "png": mime = "image/png"
        case "jpg", "jpeg": mime = "image/jpeg"
        case "mp4": mime = "video/mp4"
        case "mov": mime = "video/quicktime"
        default: mime = "application/octet-stream"
        }

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(file.lastPathComponent)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: file))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let (data, response) = try await URLSession.shared.upload(for: req, from: body)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard (200..<300).contains(code) else {
            let msg = (json?["error"] as? String) ?? (json?["message"] as? String)
                ?? String(data: data, encoding: .utf8)?.prefix(200).description ?? ""
            throw UploadError(message: "HTTP \(code) \(msg)")
        }

        if let files = json?["files"] as? [Any], let first = files.first {
            if let url = first as? String { return Uploaded(url: url, id: nil) }
            if let dict = first as? [String: Any], let url = dict["url"] as? String {
                return Uploaded(url: url, id: dict["id"].map { "\($0)" })
            }
        }
        throw UploadError(message: "Unexpected response from server")
    }

    enum DeleteResult { case deleted, notFound }

    /// Deletes an uploaded file from Zipline.
    /// v4: DELETE /api/user/files/<id or name>.
    /// v3: no id in the path, so look the numeric id up by name and DELETE /api/user/files {"id": n}.
    static func delete(id: String?, url: String, server: String, token: String) async throws -> DeleteResult {
        let base = baseURL(server)
        let name = URL(string: url)?.lastPathComponent ?? ""
        guard let key = (id ?? name).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !key.isEmpty,
              let v4 = URL(string: base + "/api/user/files/" + key) else {
            throw UploadError(message: "Invalid server URL")
        }

        var req = URLRequest(url: v4)
        req.httpMethod = "DELETE"
        req.setValue(token, forHTTPHeaderField: "authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return .deleted }
        if code == 401 || code == 403 { throw httpError(code, data) }

        // Not a v4 server (or v4 couldn't find it): try the v3 API.
        guard !name.isEmpty, let list = URL(string: base + "/api/user/files") else { return .notFound }
        var listReq = URLRequest(url: list)
        listReq.setValue(token, forHTTPHeaderField: "authorization")
        let (listData, listResp) = try await URLSession.shared.data(for: listReq)
        let listCode = (listResp as? HTTPURLResponse)?.statusCode ?? 0
        if listCode == 401 || listCode == 403 { throw httpError(listCode, listData) }
        // v3 returns a bare array; v4 returns an object, which means the file really is gone.
        guard (200..<300).contains(listCode),
              let files = try? JSONSerialization.jsonObject(with: listData) as? [[String: Any]],
              let match = files.first(where: { ($0["name"] as? String) == name }),
              let fileID = match["id"] as? Int else {
            return .notFound
        }

        var delReq = URLRequest(url: list)
        delReq.httpMethod = "DELETE"
        delReq.setValue(token, forHTTPHeaderField: "authorization")
        delReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        delReq.httpBody = try JSONSerialization.data(withJSONObject: ["id": fileID])
        let (delData, delResp) = try await URLSession.shared.data(for: delReq)
        let delCode = (delResp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(delCode) { return .deleted }
        if delCode == 404 { return .notFound }
        throw httpError(delCode, delData)
    }

    private static func httpError(_ code: Int, _ data: Data) -> UploadError {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let msg = (json?["error"] as? String) ?? (json?["message"] as? String)
            ?? String(data: data, encoding: .utf8)?.prefix(200).description ?? ""
        return UploadError(message: "HTTP \(code) \(msg)")
    }
}
