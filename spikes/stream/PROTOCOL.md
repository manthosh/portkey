# Stream spike wire format (TCP, big-endian)

Every message: `u8 type | u32 length | payload`.

Host → phone
- `1` video config: repeated `u32 len | parameter set` (HEVC VPS, SPS, PPS). Sent before the first frame and with every keyframe.
- `2` frame: `u32 frameId | u64 captureNanos (host clock) | u8 isKeyframe | AVCC data` (4-byte length-prefixed NAL units, as VideoToolbox emits them).
- `4` ping: `u64 hostNanos`.

Phone → host
- `10` ack: `u32 frameId`, sent right after the frame is enqueued for display.
- `12` pong: `u64 hostNanos` echoed from the ping.

Latency estimate per frame = ackReceived − captureNanos − RTT/2.
