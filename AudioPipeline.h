//
//  AudioPipeline.h
//  v33 unified - AAC-HBR (mpeg4-generic) RTP -> PCM s16 interleaved.
//
//  Decodes the RTSP audio track (AAC-LC 48000Hz 2ch, ASC 0x1190) into a
//  ring buffer of signed 16-bit interleaved PCM. The microphone hook in
//  Tweak.xm pulls from this buffer so audio+video share ONE RTSP stream
//  and ONE clock (RTP timestamps), which removes the A/V drift caused by
//  running two independent pipelines (v32 video + v24 audio).
//

#import <Foundation/Foundation.h>

@interface AudioPipeline : NSObject

+ (instancetype)sharedPipeline;

// Feed one RTP packet that arrived on the audio interleaved channel.
// pkt points at the 12-byte RTP header; len is the total packet length.
- (void)handleRTPPacket:(const unsigned char *)pkt length:(int)len;

// Pull interleaved s16 PCM into outBuf. Returns the number of BYTES written.
// caller asks for up to maxBytes. If not enough audio is buffered, returns
// fewer bytes (silence should be padded by the caller) or 0.
- (int)pullPCMInto:(void *)outBuf maxBytes:(int)maxBytes;

// v41: sync-aware pull. Applies AVSync's frame adjustment (drop/repeat an AAC
// frame = 1024 stereo s16 frames) and the panel's ambient-floor dither.
//   abnoise      : 0..100 ambient dither amplitude (0 = off)
//   echoGuardGain: 1.0 normal; <1 duck injected level (OBSNoEcho policy)
// Returns BYTES actually written into outBuf.
- (int)pullPCMInto:(void *)outBuf maxBytes:(int)maxBytes
           abnoise:(int)abnoise echoGuardGain:(float)echoGuardGain;

// RTP timestamp (48kHz) of the most recent PCM sample handed out, exposed
// so the video side can align presentation to the audio clock.
- (uint64_t)lastAudioRTPTS;

// v42: local speaker monitor ring. The decode callback writes the same PCM to
// this ring when the monitor is enabled; AudioMonitor drains it via AudioQueue.
- (void)setMonitorEnabled:(BOOL)on;
- (int)readMonitorPCM:(void *)outBuf maxBytes:(int)maxBytes;
// v42e: current monitor-ring fill in bytes (for start pre-roll).
- (int)monitorFillBytes;

// v42: USB MPEG-TS source feeds raw AAC access units (already ADTS-framed).
- (void)feedAACAccessUnit:(const uint8_t *)au length:(size_t)len rtpTS:(uint64_t)ts;

// Reset decoder/ring on RTSP reconnect.
- (void)resetAudio;

// v42aj: reload target injection latency (ms) from
// Documents/v42_audio_buffer_ms.txt (50..4000, default 500).
- (void)reloadAudioBufConfig;
// v42ak: current target injection latency in ms (from targetFillBytes).
// VideoPipeline uses this as the feed-forward base for auto alignment:
// video lag (ms) should match the physical audio ring latency.
- (int)targetLatencyMs;

// Diagnostics
- (int)decodedAudioFrames;
- (int)audioRTSPackets;
- (NSString *)audioLastError;

@end
