---
"client-sdk-swift": minor
---

Add `RoomOptions.flexFEC`, enabled by default, and `LocalTrackPublication.set(fecProtection:)`: published video without simulcast and subscribed video now use adaptive FlexFEC by default, kept across full reconnects, and disabling the option keeps `flexfec-03` out of negotiation. `LiveKitSDK.setFlexFECEnabled` now defaults to enabled.
