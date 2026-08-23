import Foundation

nonisolated enum AppConfiguration {
    private static let values: ConfigurationValues = {
        guard
            let fileURL = Bundle.main.url(forResource: "Config", withExtension: "plist"),
            let data = try? Data(contentsOf: fileURL),
            let values = try? PropertyListDecoder().decode(ConfigurationValues.self, from: data)
        else {
            preconditionFailure(
                "Config.plist is missing or invalid; copy Config.example.plist and configure it"
            )
        }
        return values
    }()

    /// The staging URL for Debug builds and production URL for Release builds.
    static let backendBaseURL: URL = {
        #if DEBUG
        let value = values.stagingBackendBaseURL
        #else
        let value = values.productionBackendBaseURL
        #endif

        guard let url = URL(string: value), url.scheme == "https", url.host != nil else {
            preconditionFailure("The backend URL in Config.plist must be a valid HTTPS URL")
        }
        return url
    }()

    /// Public AuthKit values for the WorkOS staging Application.
    static let stagingWorkOS: WorkOSConfiguration = {
        guard let configuration = try? WorkOSConfiguration(
            clientID: values.stagingWorkOSClientID,
            callbackURL: values.stagingWorkOSCallbackURL,
            issuerURL: values.stagingWorkOSIssuerURL,
            jwksURL: values.stagingWorkOSJWKSURL
        ) else {
            preconditionFailure("The WorkOS staging values in Config.plist are invalid")
        }
        return configuration
    }()

    private struct ConfigurationValues: Decodable {
        let productionBackendBaseURL: String
        let stagingBackendBaseURL: String
        let stagingWorkOSCallbackURL: String
        let stagingWorkOSClientID: String
        let stagingWorkOSIssuerURL: String
        let stagingWorkOSJWKSURL: String

        enum CodingKeys: String, CodingKey {
            case productionBackendBaseURL = "ProductionBackendBaseURL"
            case stagingBackendBaseURL = "StagingBackendBaseURL"
            case stagingWorkOSCallbackURL = "StagingWorkOSCallbackURL"
            case stagingWorkOSClientID = "StagingWorkOSClientID"
            case stagingWorkOSIssuerURL = "StagingWorkOSIssuerURL"
            case stagingWorkOSJWKSURL = "StagingWorkOSJWKSURL"
        }
    }
}
