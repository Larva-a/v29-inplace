//
//  AudioDiag.h
//  WeChat audio-path diagnostic (v42n).
//
//  LOG-ONLY probes: record which iOS audio capture API the host app uses.
//  Installed ONLY when V41DetectPlatform() == WeChat, so Douyin builds are
//  behaviourally unchanged. No new framework / dylib dependency (uses only
//  libSystem + objc + AudioToolbox which are already linked).
//

#ifndef V41_AUDIO_DIAG_H
#define V41_AUDIO_DIAG_H

#ifdef __cplusplus
extern "C" {
#endif

// Install all probes. Safe to call once; internally idempotent.
void V41AudioDiagInstall(void);

// Emit a summary of probe counters into the log (called at install and can be
// called again later to snapshot which paths fired).
void V41AudioDiagDump(const char *tag);

#ifdef __cplusplus
}
#endif

#endif
