import Foundation
import HTTPTypes

/// The address of a WebSocket endpoint of the control plane at `serverURL`.
func websocketURL(serverURL: URL, path: String) throws -> URL {
    let request = HTTPRequest(method: .get, scheme: nil, authority: nil, path: path)
    let httpURL = try URLSessionClientTransport.url(baseURL: serverURL, request: request)
    guard var components = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
        throw CLIError.network("Could not build the WebSocket URL.")
    }
    switch components.scheme?.lowercased() {
    case "https": components.scheme = "wss"
    case "http": components.scheme = "ws"
    default:
        throw CLIError.config("The control plane URL must use http or https.")
    }
    guard let url = components.url else {
        throw CLIError.network("Could not build the WebSocket URL.")
    }
    return url
}
