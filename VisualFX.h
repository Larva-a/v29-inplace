//
//  VisualFX.h
//  v41-complete - real image/audio effects wired to the panel sliders.
//
//  Pure C functions called on AVFoundation capture threads. No ObjC state of
//  their own; all parameters are passed in from PanelUI getters.
//

#ifndef V41_VISUALFX_H
#define V41_VISUALFX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Apply rotate / mirror / luma noise / per-frame jitter to a 420-biplanar pixel
// buffer IN PLACE, after the OBS frame has been copied into it.
//   rotate : 0/90/180/270 degrees
//   mirror : 0 off, 1 horizontal flip
//   noise  : 0..100  -> luma random amplitude (0 = off)
//   jitter : 0..100  -> per-frame uniform luma shift (0 = off)
//   frameId: monotonically increasing frame counter (drives jitter/noise seed)
void V41FXApplyPixel(void *pixelBuffer, int rotate, int mirror, int noise,
                     int jitter, uint64_t frameId);

// Apply ambient-floor dither and (optionally) echo-guard ducking to a s16
// interleaved stereo PCM block, IN PLACE.
//   abnoise : 0..100 -> low-level dither amplitude (0 = off)
//   echoGuardGain : 0.0..1.0, applied when policy == OBSNoEcho (1.0 = no duck)
void V41FXApplyPCM(int16_t *pcm, int bytes, int abnoise, float echoGuardGain);

#ifdef __cplusplus
}
#endif

#endif
