/*
 * SweetUSBPCI (macOS 27 on hotdogg, 2026-12-08): the Snapdragon's DWC3 USB controller as a PCI xHCI function, so
 * Apple's own AppleUSBXHCIPCI (26B123 KDK, prelinked by tools/kext-prelink.py) drives it.
 *
 * Apple's DRD driver for Apple silicon (AppleSynopsysUSBXHCI) cannot drive this controller: it is built around
 * Apple's wrapper hardware (ATC PHY, AUSBC pipe handler, power block). AppleUSBXHCIPCI is the generic xHCI driver
 * Macs use for third-party xHCI chips on PCIe; it matches any IOPCIDevice with class code 0x0c0330.
 *
 *   SweetUSBPCIRoot       on IOResources. Brings the controller up (kernel: sweet_usbhost_prepare in
 *                         bsd/dev/sweet_usbhost.c: power/clock check, apps SMMU identity bank for SID 0x140, DWC3
 *                         host role, xHCI reset), joins power management, and is the PCI host bridge's platform:
 *                         it answers IOPCIFamily's legacy-interrupt calls ("ResolvePCIInterrupt",
 *                         "SetDeviceInterrupts") with vector 0 of the controller below.
 *   SweetUSBInterruptController
 *                         one vector, the DWC3's level interrupt (GIC INTID 165 = SPI 133, measured with usbhost
 *                         dmatest; boot-arg sweetusbirq=N overrides), delivered in primary interrupt context through
 *                         the kernel's SPI table (pexpert/arm/pe_fiq.c sweet_spi_register/sweet_spi_mask).
 *   SweetPCIHostBridge    an IOPCIHostBridge with one device, 00:00.0: an xHCI (0x0c0330) with a 64-bit memory BAR0 of
 *                         1 MiB, INTA, no capabilities. Its only memory window is the DWC3's register block, so
 *                         IOPCIConfigurator assigns BAR0 = 0x0a600000 (checked at publish). Config space is emulated
 *                         in memory; nothing here touches the controller's registers.
 *
 * Built against IOPCIFamily-726.0.5's headers (apple-oss-distributions/IOPCIFamily), whose IOPCIBridge vtable and
 * IOPCIHostBridge size match the 26B123 binary slot for slot (checked 2026-12-08).
 */
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOInterruptController.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <IOKit/pci/IOPCIBridge.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/pci/IOPCIPrivate.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSSymbol.h>
#include <mach/kmod.h>
#include <kern/thread_call.h>
#include <kern/clock.h>
#include <libkern/OSKextLib.h>
#include <pexpert/pexpert.h>

extern "C" {
int sweet_usbhost_prepare(uint64_t *xhci_pa, uint64_t *xhci_size);     /* bsd/dev/sweet_usbhost.c */
int sweet_spi_register(uint32_t intid, void (*fn)(void *arg, uint32_t intid), void *arg);      /* pe_fiq.c */
int sweet_spi_mask(uint32_t intid, int masked);
}

#define LOG(fmt, ...) IOLog("SweetUSBPCI: " fmt "\n", ##__VA_ARGS__)

static const char *const kICName = "SweetUSBInterruptController";
static const char *const kBarPAKey = "sweet-xhci-bar0-pa";
static const char *const kBarSizeKey = "sweet-xhci-bar0-size";

/* ------------------------------------------------------------------------------------------------------------- */

class SweetUSBInterruptController : public IOInterruptController {
	OSDeclareDefaultStructors(SweetUSBInterruptController);
	uint32_t intid;
	static void spi(void *arg, uint32_t intid);
	/* v25: interrupt-storm guard and statistics (v24 froze with the controller running) */
	IOMemoryMap *regMap;
	volatile uint8_t *regs;
	uint32_t imanOff;
	volatile uint64_t nIrq, nStill, nStorms;
	volatile uint32_t window;
	volatile bool stormMasked;
	uint64_t lastIrq;
	/* v29: PORTSC changes are logged; stale change bits on an empty port are cleared (see tick) */
	uint32_t lastPortsc[2];
	uint32_t staleTicks[2];
	uint32_t rd(uint32_t off) { return *(volatile uint32_t *)(regs + off); }
	void wr(uint32_t off, uint32_t v) { *(volatile uint32_t *)(regs + off) = v; __asm__ volatile ("dsb sy" ::: "memory"); }
public:
	bool initWithIntid(uint32_t intid);
	void mapRegisters(uint64_t pa);
	void tick(bool verbose);
	virtual IOReturn handleInterrupt(void *refCon, IOService *nub, int source) APPLE_KEXT_OVERRIDE;
	virtual bool vectorCanBeShared(IOInterruptVectorNumber, IOInterruptVector *) APPLE_KEXT_OVERRIDE;
	virtual void initVector(IOInterruptVectorNumber, IOInterruptVector *) APPLE_KEXT_OVERRIDE;
	virtual int getVectorType(IOInterruptVectorNumber, IOInterruptVector *) APPLE_KEXT_OVERRIDE;
	virtual void disableVectorHard(IOInterruptVectorNumber, IOInterruptVector *) APPLE_KEXT_OVERRIDE;
	virtual void enableVector(IOInterruptVectorNumber, IOInterruptVector *) APPLE_KEXT_OVERRIDE;
};
OSDefineMetaClassAndStructors(SweetUSBInterruptController, IOInterruptController);

bool
SweetUSBInterruptController::initWithIntid(uint32_t i)
{
	if (!init()) {
		return false;
	}
	intid = i;
	vectors = IONew(IOInterruptVector, 1);
	if (vectors == NULL) {
		return false;
	}
	bzero(vectors, sizeof(IOInterruptVector));
	vectors[0].interruptLock = IOLockAlloc();
	if (vectors[0].interruptLock == NULL) {
		return false;
	}
	sweet_spi_mask(intid, 1);
	if (sweet_spi_register(intid, &SweetUSBInterruptController::spi, this) != 0) {
		LOG("cannot register GIC INTID %u", intid);
		return false;
	}
	return true;
}

void
SweetUSBInterruptController::spi(void *arg, uint32_t)
{
	static_cast<SweetUSBInterruptController *>(arg)->handleInterrupt(NULL, NULL, 0);
}

IOReturn
SweetUSBInterruptController::handleInterrupt(void *, IOService *, int)
{
	IOInterruptVector *v = &vectors[0];
	v->interruptActive = 1;
	__builtin_arm_dmb(0xb);
	nIrq++;
	if (++window > 20000 && !stormMasked) {
		/* more than 20000 in this second: something is not acknowledging the level line; mask it until the
		 * 1 s tick (the system stays usable, and the tick logs the registers) */
		stormMasked = true;
		nStorms++;
		sweet_spi_mask(intid, 1);
	}
	if (!v->interruptDisabledSoft && v->interruptRegistered) {
		v->handler(v->target, v->refCon, v->nub, v->source);
		if (regs && (rd(imanOff) & 1)) {
			nStill++;               /* the handler left IMAN.IP set: the line stays asserted */
		}
	} else {
		/* soft-disabled (the event source's work loop has not re-enabled it yet): hold the level line masked */
		v->interruptDisabledHard = 1;
		disableVectorHard(0, v);
	}
	__builtin_arm_dmb(0xb);
	v->interruptActive = 0;
	return kIOReturnSuccess;
}

void
SweetUSBInterruptController::mapRegisters(uint64_t pa)
{
	IODeviceMemory *dm = IODeviceMemory::withRange((IOPhysicalAddress)pa, 0x1000);
	regMap = dm ? dm->map(kIOMapInhibitCache) : NULL;
	OSSafeReleaseNULL(dm);
	if (regMap) {
		regs = (volatile uint8_t *)regMap->getVirtualAddress();
		imanOff = (rd(0x18) & ~0x1fu) + 0x20;   /* RTSOFF + interrupter 0 */
	}
}

void
SweetUSBInterruptController::tick(bool verbose)
{
	uint32_t w = window;
	window = 0;
	bool storm = stormMasked;
	bool portChanged = false;
	if (regs) {
		uint32_t op = rd(0) & 0xff;
		for (int i = 0; i < 2; i++) {
			uint32_t v = rd(op + 0x400 + 0x10 * i);
			if (v != lastPortsc[i]) {
				portChanged = true;
			}
			/*
			 * xHCI raises a Port Status Change Event only when a change bit goes 0 -> 1. A change left set
			 * (v28: CSC from a connect/disconnect blip while the dock negotiated power) silences every later
			 * connect: the dock then sat at PORTSC 0x206e1 with no event and AppleUSBXHCIPort never knew.
			 * Change bits (CSC..CEC, 17-23) set, no device (CCS 0), no interrupt and the same PORTSC for 3 s:
			 * clear them, writing back only the RO/RWS bits (never PED, PR or LWS).
			 */
			uint32_t changes = v & 0x00fe0000u;
			/* v40: port 1 only: the USB 3 port (2) has no PIPE clock and a write to it wedges the port registers */
			if (i == 0 && changes && !(v & 1) && nIrq == lastIrq && v == lastPortsc[i]) {
				if (++staleTicks[i] >= 3) {
					wr(op + 0x400 + 0x10 * i, (v & 0xce00ffe9u) | changes);
					LOG("port %d: stale change bits %08x on an empty port for 3 s (PORTSC %08x -> %08x): cleared",
					    i + 1, changes, v, rd(op + 0x400 + 0x10 * i));
					staleTicks[i] = 0;
				}
			} else {
				staleTicks[i] = 0;
			}
			lastPortsc[i] = v;
		}
	}
	if (regs && (verbose || storm || nIrq != lastIrq || portChanged)) {
		uint32_t op = rd(0) & 0xff;
		LOG("irq INTID %u: %u/s (total %llu, IMAN.IP left set %llu, storms %llu%s) USBCMD %08x USBSTS %08x "
		    "IMAN0 %08x PORTSC1 %08x PORTSC2 %08x", intid, w, nIrq, nStill, nStorms, storm ? ", MASKED this second" : "",
		    rd(op), rd(op + 4), rd(imanOff), rd(op + 0x400), rd(op + 0x410));
	}
	lastIrq = nIrq;
	if (storm) {
		stormMasked = false;
		if (!vectors[0].interruptDisabledHard) {
			sweet_spi_mask(intid, 0);
		}
	}
}

bool
SweetUSBInterruptController::vectorCanBeShared(IOInterruptVectorNumber, IOInterruptVector *)
{
	return false;
}

void
SweetUSBInterruptController::initVector(IOInterruptVectorNumber, IOInterruptVector *)
{
}

int
SweetUSBInterruptController::getVectorType(IOInterruptVectorNumber, IOInterruptVector *)
{
	return kIOInterruptTypeLevel;
}

void
SweetUSBInterruptController::disableVectorHard(IOInterruptVectorNumber, IOInterruptVector *)
{
	sweet_spi_mask(intid, 1);
}

void
SweetUSBInterruptController::enableVector(IOInterruptVectorNumber, IOInterruptVector *)
{
	sweet_spi_mask(intid, 0);
}

/* ------------------------------------------------------------------------------------------------------------- */

class SweetUSBPCIRoot : public IOService {
	OSDeclareDefaultStructors(SweetUSBPCIRoot);
	SweetUSBInterruptController *ic;
	const OSSymbol *icName;
	IONotifier *xhciNotifier;
	IOWorkLoop *wl;
	IOTimerEventSource *usableTimer;
	IOTimerEventSource *statsTimer;
	int statsTicks;
	void statsTick(IOTimerEventSource *t);
	IONotifier *portNotifier;
	OSArray *pending;               /* services still to be held usable, and their try counts */
	OSArray *pendingTries;
	bool xhciPublished(void *ref, IOService *xhci, IONotifier *n);
	void usableTick(IOTimerEventSource *t);
	IOReturn queueUsable(void *svc, void *, void *, void *);
	/* v33: USB devices too (see deviceTick) */
	OSArray *heldPorts;
	OSArray *heldDevices;
	IOTimerEventSource *deviceTimer;
	void deviceTick(IOTimerEventSource *t);
public:
	virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
	virtual IOReturn setPowerState(unsigned long state, IOService *) APPLE_KEXT_OVERRIDE;
	virtual IOReturn callPlatformFunction(const OSSymbol *functionName, bool waitForFunction, void *param1,
	    void *param2, void *param3, void *param4) APPLE_KEXT_OVERRIDE;
};
OSDefineMetaClassAndStructors(SweetUSBPCIRoot, IOService);

static IOPMPowerState gRootPowerStates[2] = {
	{ kIOPMPowerStateVersion1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
	{ kIOPMPowerStateVersion1, kIOPMPowerOn | kIOPMDeviceUsable | kIOPMInitialDeviceState, kIOPMPowerOn, kIOPMPowerOn,
	  0, 0, 0, 0, 0, 0, 0, 0 },
};

bool
SweetUSBPCIRoot::start(IOService *provider)
{
	uint32_t enable = 1, irq = 165;
	PE_parse_boot_argn("sweetusbhost", &enable, sizeof(enable));
	PE_parse_boot_argn("sweetusbirq", &irq, sizeof(irq));
	if (!enable) {
		LOG("off (boot-arg sweetusbhost=0)");
		return false;
	}
	if (!IOService::start(provider)) {
		return false;
	}
	uint64_t pa = 0, size = 0;
	int err = sweet_usbhost_prepare(&pa, &size);
	if (err) {
		LOG("controller bring-up failed (%d): no USB host", err);
		return false;
	}
	setProperty(kBarPAKey, pa, 64);
	setProperty(kBarSizeKey, size, 64);

	ic = OSTypeAlloc(SweetUSBInterruptController);
	if (ic == NULL || !ic->initWithIntid(irq)) {
		LOG("interrupt controller setup failed");
		return false;
	}
	icName = OSSymbol::withCString(kICName);
	getPlatform()->registerInterruptController(const_cast<OSSymbol *>(icName), ic);

	PMinit();
	getPMRootDomain()->joinPMtree(this);
	registerPowerDriver(this, gRootPowerStates, 2);
	changePowerStateTo(1);

	/*
	 * v19-v22: AppleUSBXHCI powers an idle controller fully off ~3 ms after start and expects a PCI wake (PME) on a
	 * connect; this function has none, so a plugged device was never seen (PORTSC showed it, USBCMD.RS was 0). Hold
	 * the controller at its usable state: makeUsable() is the public client request, combined with the driver's
	 * own desire by power management, so the idle policy can no longer turn it off.
	 */
	wl = IOWorkLoop::workLoop();
	usableTimer = wl ? IOTimerEventSource::timerEventSource(this,
	    OSMemberFunctionCast(IOTimerEventSource::Action, this, &SweetUSBPCIRoot::usableTick)) : NULL;
	if (usableTimer) {
		wl->addEventSource(usableTimer);
	}
	ic->mapRegisters(pa);
	statsTimer = wl ? IOTimerEventSource::timerEventSource(this,
	    OSMemberFunctionCast(IOTimerEventSource::Action, this, &SweetUSBPCIRoot::statsTick)) : NULL;
	if (statsTimer) {
		wl->addEventSource(statsTimer);
		statsTimer->setTimeoutMS(1000);
	}
	pending = OSArray::withCapacity(8);
	pendingTries = OSArray::withCapacity(8);
	heldPorts = OSArray::withCapacity(8);
	heldDevices = OSArray::withCapacity(8);
	deviceTimer = wl ? IOTimerEventSource::timerEventSource(this,
	    OSMemberFunctionCast(IOTimerEventSource::Action, this, &SweetUSBPCIRoot::deviceTick)) : NULL;
	if (deviceTimer) {
		wl->addEventSource(deviceTimer);
		deviceTimer->setTimeoutMS(100);
	}
	/* v25: the controller and every USB port (root ports and hub ports: AppleUSBHostPort) idle into a suspended
	 * or off state that only a wake signal ends (v25: the root port suspended 1 s after boot and dropped the dock's
	 * connect); hold them all usable */
	static const char *const held[] = { "AppleUSBXHCIPCI", "AppleUSBHostPort" };
	for (unsigned i = 0; i < 2; i++) {
		OSDictionary *xm = IOService::serviceMatching(held[i]);
		if (xm) {
			IONotifier *n = addMatchingNotification(gIOFirstPublishNotification, xm,
			    OSMemberFunctionCast(IOServiceMatchingNotificationHandler, this, &SweetUSBPCIRoot::xhciPublished), this);
			if (i == 0) {
				xhciNotifier = n;
			} else {
				portNotifier = n;
			}
			xm->release();
		}
	}

	LOG("xHCI at %#llx (BAR0 %#llx bytes), GIC INTID %u: publishing the PCI host bridge's provider", pa, size, irq);
	registerService();
	return true;
}

bool
SweetUSBPCIRoot::xhciPublished(void *, IOService *x, IONotifier *)
{
	/* v23: at first publish a driver has not run PMinit yet (makeUsable -> kIOPMNotYetInitialized, 0x8): queue it
	 * on our work loop and retry every 50 ms until power management takes the request (up to 10 s each) */
	if (wl && usableTimer && pending && pendingTries) {
		wl->runAction(OSMemberFunctionCast(IOWorkLoop::Action, this, &SweetUSBPCIRoot::queueUsable), this, x);
	}
	return true;
}

IOReturn
SweetUSBPCIRoot::queueUsable(void *svc, void *, void *, void *)
{
	OSNumber *zero = OSNumber::withNumber(0ULL, 32);
	if (heldPorts && ((IOService *)svc)->metaCast("AppleUSBHostPort")) {
		heldPorts->setObject((IOService *)svc);
	}
	if (zero) {
		pending->setObject((IOService *)svc);
		pendingTries->setObject(zero);
		zero->release();
	}
	usableTimer->setTimeoutMS(50);
	return kIOReturnSuccess;
}

/*
 * v33: a new IOUSBHostDevice joins power management at a low state and its port follows it down: v32 suspended the
 * root port (U3, PORTSC1 0e000e63) 0.3 ms after the dock's device joined, before its first GET_DESCRIPTOR, and
 * nothing raised it again (the request sat 5 s and enumeration failed). The device only registers after it
 * enumerates, so no publish notification sees it: every 100 ms, look under each held port for an IOUSBHostDevice
 * child not yet held and hold it powered on like the ports (makeUsable + changePowerStateTo(highest)).
 */
void
SweetUSBPCIRoot::deviceTick(IOTimerEventSource *)
{
	for (int i = (int)heldDevices->getCount() - 1; i >= 0; i--) {
		IOService *d = OSDynamicCast(IOService, heldDevices->getObject((unsigned)i));
		if (!d || d->isInactive()) {
			heldDevices->removeObject((unsigned)i);
		}
	}
	for (int i = (int)heldPorts->getCount() - 1; i >= 0; i--) {
		IOService *port = OSDynamicCast(IOService, heldPorts->getObject((unsigned)i));
		if (!port || port->isInactive()) {
			heldPorts->removeObject((unsigned)i);
			continue;
		}
		OSIterator *it = port->getChildIterator(gIOServicePlane);
		if (!it) {
			continue;
		}
		OSObject *o;
		while ((o = it->getNextObject())) {
			IOService *dev = OSDynamicCast(IOService, o);
			if (!dev || dev->isInactive() || !dev->metaCast("IOUSBHostDevice")) {
				continue;
			}
			bool known = false;
			for (unsigned k = 0; k < heldDevices->getCount() && !known; k++) {
				known = heldDevices->getObject(k) == dev;
			}
			if (!known) {
				heldDevices->setObject(dev);
				LOG("%s: new USB device under %s: holding it powered on", dev->getName(), port->getName());
				queueUsable(dev, NULL, NULL, NULL);
			}
		}
		it->release();
	}
	deviceTimer->setTimeoutMS(100);
}

void
SweetUSBPCIRoot::statsTick(IOTimerEventSource *)
{
	statsTicks++;
	ic->tick(statsTicks <= 30 || (statsTicks % 30) == 0);  /* every second for 30 s, then every 30 s or on change */
	statsTimer->setTimeoutMS(1000);
}

void
SweetUSBPCIRoot::usableTick(IOTimerEventSource *)
{
	for (int i = (int)pending->getCount() - 1; i >= 0; i--) {
		IOService *svc = OSDynamicCast(IOService, pending->getObject(i));
		OSNumber *tries = OSDynamicCast(OSNumber, pendingTries->getObject(i));
		unsigned n = tries ? tries->unsigned32BitValue() + 1 : 1;
		/*
		 * v26: makeUsable alone is pre-empted by the driver's own lower requests (its changePowerStateToPriv from an
		 * idle timer: the root port suspended again 1 s after boot). changePowerStateTo(n) is the floor the driver's
		 * idle logic cannot go below (IOService.h); use the highest state the service accepts, then makeUsable.
		 */
		IOReturn r = kIOReturnNoDevice;
		unsigned long floor = 0;
		if (svc && !svc->isInactive()) {
			r = svc->makeUsable();
			if (r == kIOReturnSuccess) {
				/* an ordinal past the last state is clamped to the highest one (IOServicePM.cpp
				 * handleRequestPowerState), so this is "the service's highest power state, whatever it is" */
				r = svc->changePowerStateTo(255);
				floor = 255;
			}
		}
		if (r == kIOReturnSuccess || r == kIOReturnNoDevice || n >= 200) {
			LOG("%s: %s (makeUsable+changePowerStateTo(highest) %#x, floor %lu, after %u tries)", svc ? svc->getName() : "?",
			    r == kIOReturnSuccess ? "held powered on" : "NOT held", r, floor, n);
			pending->removeObject((unsigned)i);
			pendingTries->removeObject((unsigned)i);
		} else if (tries) {
			tries->setValue(n);
		}
	}
	if (pending->getCount()) {
		usableTimer->setTimeoutMS(50);
	}
}

IOReturn
SweetUSBPCIRoot::setPowerState(unsigned long, IOService *)
{
	return kIOPMAckImplied;
}

IOReturn
SweetUSBPCIRoot::callPlatformFunction(const OSSymbol *fn, bool wait, void *p1, void *p2, void *p3, void *p4)
{
	if (fn->isEqualTo("ResolvePCIInterrupt")) {
		/* (provider, device number, pin, &irq): INTA of 00:00.0 is our controller's vector 0 */
		if (p4) {
			*(uint32_t *)p4 = 0;
		}
		return kIOReturnSuccess;
	}
	if (fn->isEqualTo("SetDeviceInterrupts")) {
		/* (nub, &vectors, count, exclusive): name our controller in the nub's interrupt properties */
		IOService *nub = (IOService *)p1;
		uint32_t *vec = (uint32_t *)p2;
		uintptr_t count = (uintptr_t)p3;
		if (nub == NULL || vec == NULL) {
			return kIOReturnBadArgument;
		}
		/* collections already in the registry are immutable (OSCollection panics on a change, v15): copy the
		 * nub's arrays (IOPCIDevice::getProperty put empty ones there), append, and set the copies */
		OSArray *oldCtl = OSDynamicCast(OSArray, nub->IOService::getProperty(gIOInterruptControllersKey));
		OSArray *oldSpec = OSDynamicCast(OSArray, nub->IOService::getProperty(gIOInterruptSpecifiersKey));
		OSArray *ctl = oldCtl ? OSArray::withArray(oldCtl, oldCtl->getCount() + (unsigned)count) :
		    OSArray::withCapacity((unsigned)count);
		OSArray *spec = oldSpec ? OSArray::withArray(oldSpec, oldSpec->getCount() + (unsigned)count) :
		    OSArray::withCapacity((unsigned)count);
		if (ctl == NULL || spec == NULL) {
			OSSafeReleaseNULL(ctl);
			OSSafeReleaseNULL(spec);
			return kIOReturnNoMemory;
		}
		for (uintptr_t i = 0; i < count; i++) {
			OSData *d = OSData::withBytes(&vec[i], sizeof(vec[i]));
			if (d == NULL) {
				ctl->release();
				spec->release();
				return kIOReturnNoMemory;
			}
			ctl->setObject(icName);
			spec->setObject(d);
			d->release();
		}
		nub->setProperty(gIOInterruptControllersKey, ctl);
		nub->setProperty(gIOInterruptSpecifiersKey, spec);
		ctl->release();
		spec->release();
		LOG("%s: interrupt -> %s vector %u", nub->getName(), kICName, count ? vec[0] : 0);
		return kIOReturnSuccess;
	}
	return IOService::callPlatformFunction(fn, wait, p1, p2, p3, p4);
}

/* ------------------------------------------------------------------------------------------------------------- */

class SweetPCIHostBridge : public IOPCIHostBridge {
	OSDeclareDefaultStructors(SweetPCIHostBridge);
public:
	virtual bool configure(IOService *provider) APPLE_KEXT_OVERRIDE;
	virtual UInt8 firstBusNum(void) APPLE_KEXT_OVERRIDE;
	virtual UInt8 lastBusNum(void) APPLE_KEXT_OVERRIDE;
	virtual IODeviceMemory *ioDeviceMemory(void) APPLE_KEXT_OVERRIDE;
	virtual UInt32 configRead32(IOPCIAddressSpace space, UInt8 offset) APPLE_KEXT_OVERRIDE;
	virtual void configWrite32(IOPCIAddressSpace space, UInt8 offset, UInt32 data) APPLE_KEXT_OVERRIDE;
	virtual UInt16 configRead16(IOPCIAddressSpace space, UInt8 offset) APPLE_KEXT_OVERRIDE;
	virtual void configWrite16(IOPCIAddressSpace space, UInt8 offset, UInt16 data) APPLE_KEXT_OVERRIDE;
	virtual UInt8 configRead8(IOPCIAddressSpace space, UInt8 offset) APPLE_KEXT_OVERRIDE;
	virtual void configWrite8(IOPCIAddressSpace space, UInt8 offset, UInt8 data) APPLE_KEXT_OVERRIDE;
	virtual IOPCIAddressSpace getBridgeSpace(void) APPLE_KEXT_OVERRIDE;
	virtual bool publishNub(IOPCIDevice *nub, UInt32 index) APPLE_KEXT_OVERRIDE;
private:
	/* IOPCIBridge's: the nub is not in the device tree plane, so build its IODeviceMemory from the
	 * configurator's "assigned-addresses" directly (PCI memory address == CPU physical address here) */
	virtual IOReturn getDTNubAddressing(IOPCIDevice *nub) APPLE_KEXT_OVERRIDE;
};
OSDefineMetaClassAndStructors(SweetPCIHostBridge, IOPCIHostBridge);

/* the emulated function's config space: 256 bytes, little-endian, plus the BAR sizing state */
static struct {
	IOSimpleLock *lock;
	uint8_t cfg[256];
	uint64_t bar0_size;
	uint64_t bar0_pa;
} gFn;

#define CFG32(off) (*(uint32_t *)&gFn.cfg[(off)])

static void
fn_reset(uint64_t pa, uint64_t size)
{
	bzero(gFn.cfg, sizeof(gFn.cfg));
	gFn.bar0_pa = pa;
	gFn.bar0_size = size;
	CFG32(0x00) = 0x0001u << 16 | 0x17cbu;          /* vendor Qualcomm, device 1 */
	CFG32(0x04) = 0;                                /* command 0, status 0 (no capability list) */
	CFG32(0x08) = 0x0c033001u;                      /* class xHCI (0c/03/30), revision 1 */
	CFG32(0x0c) = 0;                                /* header type 0, single function */
	CFG32(0x10) = 0x4;                              /* BAR0: memory, 64-bit, non-prefetchable, unassigned */
	CFG32(0x14) = 0;
	CFG32(0x2c) = 0x0001u << 16 | 0x17cbu;          /* subsystem */
	CFG32(0x3c) = 0x0100u;                          /* interrupt pin INTA, line 0 */
}

static bool
fn_present(IOPCIAddressSpace s)
{
	return s.s.busNum == 0 && s.s.deviceNum == 0 && s.s.functionNum == 0;
}

static uint32_t
fn_read32(IOPCIAddressSpace s, uint32_t off)
{
	if (!fn_present(s)) {
		return 0xffffffff;
	}
	if (off >= sizeof(gFn.cfg)) {
		return 0;                       /* no extended capabilities */
	}
	return CFG32(off & ~3u);
}

static void
fn_write32(IOPCIAddressSpace s, uint32_t off, uint32_t v, uint32_t mask)
{
	if (!fn_present(s) || off >= sizeof(gFn.cfg)) {
		return;
	}
	off &= ~3u;
	uint32_t cur = CFG32(off), nv = (cur & ~mask) | (v & mask);
	switch (off) {
	case 0x04:                              /* command: memory space, bus master, SERR, INTx disable */
		CFG32(off) = (cur & ~0x0547u) | (nv & 0x0547u & 0xffff);
		break;
	case 0x0c:                              /* cache line size, latency timer */
		CFG32(off) = (cur & ~0xffffu) | (nv & 0xffffu);
		break;
	case 0x10:                              /* BAR0 low: size alignment, type bits read-only */
		CFG32(off) = (nv & ~(uint32_t)(gFn.bar0_size - 1) & ~0xfu) | 0x4;
		break;
	case 0x14:                              /* BAR0 high: all writable (BAR below 4 GiB... or not) */
		CFG32(off) = nv;
		break;
	case 0x3c:                              /* interrupt line */
		CFG32(off) = (cur & ~0xffu) | (nv & 0xffu);
		break;
	default:                                /* everything else read-only */
		break;
	}
}

static uint32_t
fullOffset(IOPCIAddressSpace s, UInt8 offset)
{
	return ((uint32_t)s.es.registerNumExtended << 8) | offset;
}

bool
SweetPCIHostBridge::configure(IOService *provider)
{
	OSNumber *pa = OSDynamicCast(OSNumber, provider->getProperty(kBarPAKey));
	OSNumber *size = OSDynamicCast(OSNumber, provider->getProperty(kBarSizeKey));
	if (pa == NULL || size == NULL) {
		LOG("provider has no xHCI register block");
		return false;
	}
	gFn.lock = IOSimpleLockAlloc();
	fn_reset(pa->unsigned64BitValue(), size->unsigned64BitValue());
	/* the host bridge's only memory window: exactly the xHCI block, so BAR0 lands on it */
	if (!addBridgeMemoryRange((IOPhysicalAddress)gFn.bar0_pa, (IOPhysicalLength)gFn.bar0_size, true)) {
		LOG("addBridgeMemoryRange failed");
		return false;
	}
	LOG("host bridge window %#llx+%#llx, one xHCI function at 00:00.0", gFn.bar0_pa, gFn.bar0_size);
	return IOPCIHostBridge::configure(provider);
}

UInt8
SweetPCIHostBridge::firstBusNum(void)
{
	return 0;
}

UInt8
SweetPCIHostBridge::lastBusNum(void)
{
	return 0;
}

IODeviceMemory *
SweetPCIHostBridge::ioDeviceMemory(void)
{
	return NULL;
}

IOPCIAddressSpace
SweetPCIHostBridge::getBridgeSpace(void)
{
	IOPCIAddressSpace s;
	s.bits = 0;
	return s;
}

UInt32
SweetPCIHostBridge::configRead32(IOPCIAddressSpace s, UInt8 offset)
{
	IOSimpleLockLock(gFn.lock);
	uint32_t v = fn_read32(s, fullOffset(s, offset));
	IOSimpleLockUnlock(gFn.lock);
	return v;
}

UInt16
SweetPCIHostBridge::configRead16(IOPCIAddressSpace s, UInt8 offset)
{
	uint32_t off = fullOffset(s, offset);
	return (UInt16)(configRead32(s, offset & ~3) >> (8 * (off & 2)));
}

UInt8
SweetPCIHostBridge::configRead8(IOPCIAddressSpace s, UInt8 offset)
{
	uint32_t off = fullOffset(s, offset);
	return (UInt8)(configRead32(s, offset & ~3) >> (8 * (off & 3)));
}

void
SweetPCIHostBridge::configWrite32(IOPCIAddressSpace s, UInt8 offset, UInt32 data)
{
	IOSimpleLockLock(gFn.lock);
	fn_write32(s, fullOffset(s, offset), data, 0xffffffffu);
	IOSimpleLockUnlock(gFn.lock);
}

void
SweetPCIHostBridge::configWrite16(IOPCIAddressSpace s, UInt8 offset, UInt16 data)
{
	uint32_t sh = 8 * (offset & 2);
	IOSimpleLockLock(gFn.lock);
	fn_write32(s, fullOffset(s, offset), (uint32_t)data << sh, 0xffffu << sh);
	IOSimpleLockUnlock(gFn.lock);
}

void
SweetPCIHostBridge::configWrite8(IOPCIAddressSpace s, UInt8 offset, UInt8 data)
{
	uint32_t sh = 8 * (offset & 3);
	IOSimpleLockLock(gFn.lock);
	fn_write32(s, fullOffset(s, offset), (uint32_t)data << sh, 0xffu << sh);
	IOSimpleLockUnlock(gFn.lock);
}

IOReturn
SweetPCIHostBridge::getDTNubAddressing(IOPCIDevice *nub)
{
	OSData *ad = OSDynamicCast(OSData, nub->getProperty("assigned-addresses"));
	if (ad == NULL) {
		return kIOReturnSuccess;
	}
	OSArray *arr = OSArray::withCapacity(2);
	if (arr == NULL) {
		return kIOReturnNoMemory;
	}
	/* IOPCIPhysicalAddress as IOPCIFamily lays it out on arm64: physHi, physLo, physMid, lengthLo, lengthHi
	 * (not the Open Firmware order of x86's: v16 read 0x0a600000 as the high word and got no device memory) */
	const IOPCIPhysicalAddress *r = (const IOPCIPhysicalAddress *)ad->getBytesNoCopy();
	unsigned n = ad->getLength() / sizeof(IOPCIPhysicalAddress);
	for (unsigned i = 0; i < n; i++) {
		uint64_t phys = ((uint64_t)r[i].physMid << 32) | r[i].physLo;
		uint64_t len = ((uint64_t)r[i].lengthHi << 32) | r[i].lengthLo;
		IODeviceMemory *dm = IODeviceMemory::withRange((IOPhysicalAddress)phys, (IOPhysicalLength)len);
		if (dm == NULL) {
			LOG("%s: range %#x %#llx+%#llx: IODeviceMemory failed", nub->getName(), r[i].physHi.bits, phys, len);
			continue;
		}
		dm->setTag(r[i].physHi.bits);
		arr->setObject(dm);
		dm->release();
		LOG("%s: assigned %#x -> %#llx+%#llx", nub->getName(), r[i].physHi.bits, phys, len);
	}
	if (arr->getCount() == 0) {
		LOG("%s: no device memory from assigned-addresses (%u bytes)", nub->getName(), ad->getLength());
	}
	if (arr->getCount()) {
		nub->setProperty(gIODeviceMemoryKey, arr);
	}
	arr->release();
	return kIOReturnSuccess;
}

static void
sweet_dt_detach(IORegistryEntry *e, const char *when)
{
	const IORegistryPlane *dt = IORegistryEntry::getPlane(kIODeviceTreePlane);
	if (dt != NULL && e->inPlane(dt)) {
		e->detachAll(dt);
		LOG("%s: taken out of the device tree plane (%s; diskarbitrationd needs a device tree path or none)",
		    e->getName(), when);
	}
}

bool
SweetPCIHostBridge::publishNub(IOPCIDevice *nub, UInt32 index)
{
	uint64_t bar = ((uint64_t)CFG32(0x14) << 32) | (CFG32(0x10) & ~0xfu);
	if (bar != gFn.bar0_pa) {
		LOG("%s: BAR0 assigned %#llx, not the xHCI block %#llx: not publishing it", nub->getName(), bar, gFn.bar0_pa);
		return false;
	}
	LOG("%s: xHCI 00:00.0, BAR0 %#llx, command %#x: publishing", nub->getName(), bar, CFG32(0x04) & 0xffff);
	/*
	 * 2026-12-08 (v42): IOPCIFamily puts the nub in the device tree plane under this bridge, which is not in that
	 * plane, so the nub has no device tree path (IORegistryEntryGetPath 0xe00002c2). diskarbitrationd's
	 * DADiskCreateFromIOMedia takes the first device-tree-plane parent of a disk as its bus and gives up when that
	 * path fails: "unable to create disk" for every USB disk, no diskutil, no automount (userland/usb/dacheck.c).
	 * Nothing needs the nub there (its memory comes from getDTNubAddressing below): take it out, before and after.
	 */
	sweet_dt_detach(nub, "before publish");
	bool ok = IOPCIHostBridge::publishNub(nub, index);
	sweet_dt_detach(nub, "after publish");
	return ok;
}

/* ------------------------------------------------------------------------------------------------------------- */

/*
 * 2026-12-09 (v45): the FAT and exFAT kexts are prelinked (kexts/usb-host.txt) but have no IOKit personality, so nothing
 * starts them; on a Mac mount_msdos asks kmutil/kernelmanagerd to, which does not work here ("Operation not supported
 * by device", lsvfs without msdos). Start them by identifier a few seconds into boot, off the kext-load path.
 */
static const char *const sweet_fs_kexts[] = { "com.apple.filesystems.msdosfs", "com.apple.filesystems.exfat" };

static void
sweet_fs_start(thread_call_param_t, thread_call_param_t)
{
	for (unsigned i = 0; i < sizeof(sweet_fs_kexts) / sizeof(sweet_fs_kexts[0]); i++) {
		OSReturn r = OSKextLoadKextWithIdentifier(sweet_fs_kexts[i]);
		LOG("%s: start 0x%x", sweet_fs_kexts[i], r);
	}
}

extern "C" {
static kern_return_t
sweet_usbpci_start(kmod_info_t *, void *)
{
	/*
	 * v46: starting them panicked at boot, "vfs_fsadd: bad operation" (kpi_vfs.c): the 27.2 KDK's msdosfs / exfat
	 * vnode-operation tables name an operation this xnu-12377 kernel does not register. Off until that is sorted
	 * (boot-arg sweetfatstart=1 tries again).
	 */
	int fatstart = 0;
	(void)PE_parse_boot_argn("sweetfatstart", &fatstart, sizeof(fatstart));
	thread_call_t call = fatstart ? thread_call_allocate(sweet_fs_start, NULL) : NULL;
	if (call != NULL) {
		uint64_t deadline;
		clock_interval_to_deadline(5, kSecondScale, &deadline);
		thread_call_enter_delayed(call, deadline);
	}
	return KERN_SUCCESS;
}

static kern_return_t
sweet_usbpci_stop(kmod_info_t *, void *)
{
	return KERN_SUCCESS;
}

__attribute__((visibility("default"), used))
kmod_info_t kmod_info = {
	.next = NULL,
	.info_version = KMOD_INFO_VERSION,
	.id = (uint32_t)-1,
	.name = "com.sweet.driver.SweetUSBPCI",
	.version = "1.0.0",
	.reference_count = -1,
	.reference_list = NULL,
	.address = 0,
	.size = 0,
	.hdr_size = 0,
	.start = sweet_usbpci_start,
	.stop = sweet_usbpci_stop,
};
}
