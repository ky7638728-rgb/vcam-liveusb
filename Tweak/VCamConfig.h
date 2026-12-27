#ifndef VCamConfig_h
#define VCamConfig_h

// A frame is only allowed to replace the camera while the USB bridge produced a
// frame this recently. After that the real camera passes through again.
#ifndef VCAM_LIVE_MAX_FRAME_AGE
#define VCAM_LIVE_MAX_FRAME_AGE 1.5
#endif

// 0: preserve the whole stream and letterbox it into the camera buffer.
// 1: scale to fill and crop the overhanging edges.
#ifndef VCAM_LIVE_ASPECT_FILL
#define VCAM_LIVE_ASPECT_FILL 0
#endif

// While the app's bridge is connected, do not leak the real camera when the USB
// stream stalls: replace it with black until a fresh frame arrives. Set to 1 to
// pass the real camera through in that situation instead.
#ifndef VCAM_LIVE_REAL_CAMERA_WHEN_CONNECTED
#define VCAM_LIVE_REAL_CAMERA_WHEN_CONNECTED 0
#endif

#endif /* VCamConfig_h */
