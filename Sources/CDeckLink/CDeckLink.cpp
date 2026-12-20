#include "CDeckLink.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <string.h>

// The few DeckLink API declarations used here. Method order is the driver's binary interface: don't reorder.
// Entry point and interface versions match Desktop Video's CreateDeckLinkIteratorInstance_0004.
namespace {
struct DLDevice : public IUnknown {
    virtual HRESULT GetModelName(CFStringRef *) = 0;
    virtual HRESULT GetDisplayName(CFStringRef *) = 0;
};
struct DLIterator : public IUnknown {
    virtual HRESULT Next(DLDevice **) = 0;
};
struct DLStatus : public IUnknown {
    virtual HRESULT GetFlag(uint32_t, bool *) = 0;
};
const REFIID kStatusIID = {0x5F,0x55,0x82,0x00,0x40,0x28,0x49,0xBC,0xBE,0xAC,0xDB,0x3F,0xA4,0xA9,0x6E,0x46};
const uint32_t kVideoInputSignalLocked = 0x7669736C; // 'visl'

typedef DLIterator *(*CreateIterator)(void);
CreateIterator loadCreate() {
    CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, CFSTR("/Library/Frameworks/DeckLinkAPI.framework"), kCFURLPOSIXPathStyle, true);
    CFBundleRef bundle = url ? CFBundleCreate(nullptr, url) : nullptr; // kept for the life of the process
    if (url) CFRelease(url);
    return bundle ? (CreateIterator)CFBundleGetFunctionPointerForName(bundle, CFSTR("CreateDeckLinkIteratorInstance_0004")) : nullptr;
}
}

extern "C" int cdecklink_read(CDeckLinkDevice *out, int max) {
    static CreateIterator create = loadCreate();
    if (!create) return -1;
    DLIterator *it = create();
    if (!it) return -1;
    int n = 0;
    DLDevice *dev = nullptr;
    while (n < max && it->Next(&dev) == S_OK && dev) {
        CDeckLinkDevice &d = out[n++];
        memset(&d, 0, sizeof d);
        CFStringRef name = nullptr;
        if (dev->GetDisplayName(&name) == S_OK && name) {
            CFStringGetCString(name, d.name, sizeof d.name, kCFStringEncodingUTF8);
            CFRelease(name);
        }
        DLStatus *status = nullptr;
        if (dev->QueryInterface(kStatusIID, (void **)&status) == S_OK && status) {
            bool locked = false;
            d.statusKnown = status->GetFlag(kVideoInputSignalLocked, &locked) == S_OK;
            d.signalLocked = d.statusKnown && locked;
            status->Release();
        }
        dev->Release();
        dev = nullptr;
    }
    it->Release();
    return n;
}
