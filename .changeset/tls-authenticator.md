---
"client-sdk-swift": minor
---

Add `LiveKitSDK.setTLSAuthenticator(_:)`. A `TLSAuthenticator` decides server trust and supplies a client identity for the SDK's own TLS connections: the Network.framework signal connection and the SDK's HTTP requests (connection validation, the Cloud region lookup, an `EndpointTokenSource`'s token request). Apps that pin certificates or use mutual TLS can apply that policy again now that the signal connection no longer goes through URLSession. With no authenticator set, behavior is unchanged; with one, on macOS it replaces the keychain's preferred-identity selection.
