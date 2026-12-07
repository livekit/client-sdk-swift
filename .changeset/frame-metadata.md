---
"client-sdk-swift": minor
---

Add frame metadata: a publisher can send a timestamp, a frame ID and user data with each video frame, and subscribers read them per rendered frame. Turn it on with `VideoPublishOptions.frameMetadata`, supply your own values with `LocalVideoTrack.frameMetadataProvider` or `VideoFrame.metadata`, and look them up with `RemoteVideoTrack.lookupFrameMetadata(rtpTimestamp:)`. `TrackPublication.frameMetadataFeatures` tells which tracks send it. The format is the same as in the JS, Android and Rust SDKs.

Fix the first frames of a newly published track going out unencrypted with end-to-end encryption.
