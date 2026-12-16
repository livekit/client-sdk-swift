---
"client-sdk-swift": minor
---

Add `TLSOptions` and `LiveKitSDK.setTLSOptions(_:forHost:)` for the SDK's own TLS connections to a host: the Network.framework signal connection and the SDK's HTTP requests (connection validation, the Cloud region lookup, an `EndpointTokenSource`'s token request). Apps can trust a private CA (`additionalTrustAnchors`), present a client certificate for mutual TLS (`clientIdentity`, `clientCertificateChain`) and refuse a server after the system evaluation passes (`evaluator`), now that the signal connection no longer goes through URLSession. `trustAnchorsOnly` trusts only the given anchors, with the basic X.509 policy, for devices on a private CA reached by IP or holding long-lived certificates. Hosts without options, and options without an identity, keep the system defaults, including the macOS keychain's preferred identity.
