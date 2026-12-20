#pragma once
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct {
    char name[128];      // display name, as OBS stores it in a source's device_name
    bool statusKnown;    // false if the driver wouldn't say
    bool signalLocked;   // true only while video is arriving on the input
} CDeckLinkDevice;
/// Reads the name and input-lock status of each Blackmagic capture device. Read-only: never opens an input or output.
/// Returns the number of devices written, or -1 if Blackmagic Desktop Video isn't installed.
int cdecklink_read(CDeckLinkDevice *out, int max);
#ifdef __cplusplus
}
#endif
