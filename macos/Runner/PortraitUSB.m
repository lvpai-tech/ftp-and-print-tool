// Synchronous IOKit transport. Dart owns the session on a worker isolate.
#import <Foundation/Foundation.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>

#define FFI_EXPORT __attribute__((used, visibility("default")))

enum {
    portraitVendor = 0x0b4d,
    portraitProduct = 0x113f,
    // Local open errors, distinct from IOKit and Mach errors.
    noPortrait = -101,
    multiplePortraits = -102,
    noPortraitPipes = -103
};

typedef struct {
    IOUSBInterfaceInterface300 **usb;
    UInt8 input;
    UInt8 output;
} PortraitPort;

static IOReturn queryService(io_service_t service, CFUUIDRef type, CFUUIDRef iid, void **out) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn result = IOCreatePlugInInterfaceForService(
        service, type, kIOCFPlugInInterfaceID, &plugin, &score);
    if (result != kIOReturnSuccess) return result;
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(iid), out);
    (*plugin)->Release(plugin);
    return hr == S_OK && *out ? kIOReturnSuccess : kIOReturnUnsupported;
}

static IOReturn portraitInterfaces(io_iterator_t *interfaces) {
    CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
    if (!match) return kIOReturnNoMemory;
    CFDictionarySetValue(match, CFSTR(kUSBVendorID), (__bridge CFNumberRef)@(portraitVendor));
    CFDictionarySetValue(match, CFSTR(kUSBProductID), (__bridge CFNumberRef)@(portraitProduct));
    io_iterator_t devices = IO_OBJECT_NULL;
    IOReturn result = IOServiceGetMatchingServices(MACH_PORT_NULL, match, &devices);
    if (result != kIOReturnSuccess) return result;
    if (!devices) return noPortrait;
    io_service_t device = IOIteratorNext(devices);
    io_service_t extra = IOIteratorNext(devices);
    bool valid = IOIteratorIsValid(devices);
    IOObjectRelease(devices);
    if (extra) IOObjectRelease(extra);
    if (!device || extra || !valid) {
        if (device) IOObjectRelease(device);
        if (!valid) return kIOReturnNoDevice;
        return extra ? multiplePortraits : noPortrait;
    }

    // Enumerating interfaces needs no reset, configuration change or device seizure.
    IOUSBDeviceInterface320 **usb = NULL;
    result = queryService(device, kIOUSBDeviceUserClientTypeID, kIOUSBDeviceInterfaceID320,
                          (void **)&usb);
    IOObjectRelease(device);
    if (result != kIOReturnSuccess) return result;
    IOUSBFindInterfaceRequest request = {
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare,
        kIOUSBFindInterfaceDontCare, kIOUSBFindInterfaceDontCare
    };
    UInt16 vendor = 0, product = 0;
    result = (*usb)->GetDeviceVendor(usb, &vendor);
    if (result == kIOReturnSuccess) result = (*usb)->GetDeviceProduct(usb, &product);
    if (result == kIOReturnSuccess) {
        result = vendor == portraitVendor && product == portraitProduct
            ? (*usb)->CreateInterfaceIterator(usb, &request, interfaces)
            : noPortrait;
    }
    (*usb)->Release(usb);
    return result;
}

static IOReturn findPipes(PortraitPort *port) {
    IOUSBInterfaceInterface300 **usb = port->usb;
    UInt8 count = 0;
    IOReturn result = (*usb)->GetNumEndpoints(usb, &count);
    if (result != kIOReturnSuccess) return result;
    // IOKit pipe references are indices, not USB endpoint addresses.
    for (int i = 1; i <= count; ++i) {
        UInt8 direction, number, type, interval;
        UInt16 size;
        result = (*usb)->GetPipeProperties(usb, i, &direction, &number, &type, &size, &interval);
        if (result != kIOReturnSuccess) return result;
        if (type != kUSBBulk) continue;
        if (direction == kUSBIn && number == 2) port->input = i;
        if (direction == kUSBOut && number == 1) port->output = i;
    }
    return port->input && port->output ? kIOReturnSuccess : noPortraitPipes;
}

FFI_EXPORT IOReturn ZJPortraitOpen(PortraitPort **out) {
    io_iterator_t interfaces = IO_OBJECT_NULL;
    IOReturn result = portraitInterfaces(&interfaces);
    if (result != kIOReturnSuccess) return result;
    if (!interfaces) return noPortraitPipes;
    io_service_t service;
    result = noPortraitPipes;
    while ((service = IOIteratorNext(interfaces))) {
        PortraitPort port = {0};
        result = queryService(service, kIOUSBInterfaceUserClientTypeID,
                              kIOUSBInterfaceInterfaceID300, (void **)&port.usb);
        IOObjectRelease(service);
        if (result != kIOReturnSuccess) break;
        IOUSBInterfaceInterface300 **usb = port.usb;
        // Open exclusively, never evict Studio or the system driver.
        result = (*usb)->USBInterfaceOpen(usb);
        if (result == kIOReturnSuccess) {
            result = findPipes(&port);
            if (result == kIOReturnSuccess) {
                *out = malloc(sizeof(port));
                if (*out) {
                    **out = port;
                    break;
                }
                result = kIOReturnNoMemory;
            }
            (*usb)->USBInterfaceClose(usb);
        }
        (*usb)->Release(usb);
        if (result != noPortraitPipes) break;
    }
    IOObjectRelease(interfaces);
    return result;
}

FFI_EXPORT IOReturn ZJPortraitWrite(PortraitPort *port, UInt8 *data, UInt32 length) {
    return (*port->usb)->WritePipeTO(port->usb, port->output, data, length, 4000, 4000);
}

FFI_EXPORT IOReturn ZJPortraitRead(PortraitPort *port, UInt8 *data, UInt32 *length, UInt32 timeout) {
    return (*port->usb)->ReadPipeTO(port->usb, port->input, data, length, timeout, timeout);
}

FFI_EXPORT void ZJPortraitClose(PortraitPort *port) {
    (*port->usb)->USBInterfaceClose(port->usb);
    (*port->usb)->Release(port->usb);
    free(port);
}
