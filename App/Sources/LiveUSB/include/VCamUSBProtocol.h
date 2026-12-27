#ifndef VCamUSBProtocol_h
#define VCamUSBProtocol_h

#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Loopback contract between a LiveUSB receiver build and the mediaserverd tweak.
// The sender (app) is the only TCP server; the tweak is the only intended client.
#define VCAM_USB_BRIDGE_PORT 6299
#define VCAM_USB_ANNOUNCE "VCAMUSB/1\n"
#define VCAM_USB_ANNOUNCE_LENGTH 10u
#define VCAM_USB_FRAME_TYPE_H264 1u

// A frame is: uint32 BE length | uint8 type | uint32 BE sequence | double BE hostTime | payload.
// "length" counts the 13 bytes after the length field plus the payload.
#define VCAM_USB_FRAME_METADATA_LENGTH 13u
#define VCAM_USB_HEADER_LENGTH 17u
#define VCAM_USB_MAX_PAYLOAD (8u * 1024u * 1024u)
#define VCAM_USB_MAX_FRAME_LENGTH (VCAM_USB_HEADER_LENGTH + VCAM_USB_MAX_PAYLOAD)

static inline uint32_t VCamUSBReadUInt32BE(const uint8_t *bytes) {
    return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
           ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static inline uint64_t VCamUSBReadUInt64BE(const uint8_t *bytes) {
    return ((uint64_t)VCamUSBReadUInt32BE(bytes) << 32) |
           (uint64_t)VCamUSBReadUInt32BE(bytes + 4);
}

static inline void VCamUSBWriteUInt32BE(uint8_t *bytes, uint32_t value) {
    bytes[0] = (uint8_t)(value >> 24);
    bytes[1] = (uint8_t)(value >> 16);
    bytes[2] = (uint8_t)(value >> 8);
    bytes[3] = (uint8_t)value;
}

static inline void VCamUSBWriteUInt64BE(uint8_t *bytes, uint64_t value) {
    VCamUSBWriteUInt32BE(bytes, (uint32_t)(value >> 32));
    VCamUSBWriteUInt32BE(bytes + 4, (uint32_t)value);
}

static inline double VCamUSBTimeFromBits(uint64_t bits) {
    double value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline uint64_t VCamUSBBitsFromTime(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

// The caller must ensure payloadLength <= VCAM_USB_MAX_PAYLOAD.
static inline void VCamUSBWriteFrameHeader(uint8_t *destination, uint8_t type,
                                           uint32_t sequence, double hostTime,
                                           uint32_t payloadLength) {
    VCamUSBWriteUInt32BE(destination, VCAM_USB_FRAME_METADATA_LENGTH + payloadLength);
    destination[4] = type;
    VCamUSBWriteUInt32BE(destination + 5, sequence);
    VCamUSBWriteUInt64BE(destination + 9, VCamUSBBitsFromTime(hostTime));
}

static inline int VCamUSBFrameLengthIsValid(uint32_t frameLength) {
    return frameLength >= VCAM_USB_FRAME_METADATA_LENGTH &&
           frameLength <= VCAM_USB_FRAME_METADATA_LENGTH + VCAM_USB_MAX_PAYLOAD;
}

#endif /* VCamUSBProtocol_h */
