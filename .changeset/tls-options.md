---
"client-sdk-swift": minor
---

Add `TLSOptions` and `LiveKitSDK.setTLSOptions(_:forHost:)` for the SDK's own TLS connections to a host: the Network.framework signal connection and the SDK's HTTP requests (connection validation, the Cloud region lookup, an `EndpointTokenSource`'s token request). `trustRoots` (`.system`, `.systemPlus`, `.only`) decides who may issue the server certificate and `serverIdentity` (`.hostName`, `.name`, `.publicKey`) how the server is recognized: by the URL host, by a name in place of the URL host for a server dialed by IP address, or by a pinned leaf key (SPKI SHA-256, as in OkHttp and `NSPinnedDomains`) for devices with long-lived certificates. A client certificate with its chain answers mutual TLS, and an `evaluator` can refuse a server after the SDK's checks pass. Hosts without options, and options without a client identity, keep the system defaults, including the macOS keychain's preferred identity.
