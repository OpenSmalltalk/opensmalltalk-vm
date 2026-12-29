#include "sq.h"
#include "MIDIPlugin.h"

#import <Foundation/Foundation.h>
#import <CoreMIDI/CoreMIDI.h>
#import <AudioToolbox/AudioToolbox.h>
#import <os/lock.h>
#include <stdatomic.h>

extern struct VirtualMachine *interpreterProxy;

/* MIDI Parameters (used with sqMIDIParameter) */
#define sqMIDIInstalled             1
/* Read-only. Return 1 if a MIDI driver is installed, 0 if not. */

#define sqMIDIVersion               2
/* Read-only. Return the integer version number of this MIDI driver.
   The version numbering sequence is relative to a particular driver.
   That is, version 3 of the Macintosh MIDI driver is not necessarily
   related to version 3 of the Win95 MIDI driver. */

#define sqMIDIHasBuffer             3
/* Read-only. Return 1 if this MIDI driver has a time-stamped output
   buffer, 0 otherwise. Such a buffer allows the client to schedule
   MIDI output packets to be sent later. This can allow more precise
   timing, since the driver uses timer interrupts to send the data
   at the right time even if the processor is in the midst of a
   long-running Squeak primitive or is running some other application
   or system task. */

#define sqMIDIHasDurs               4
/* Read-only. Return 1 if this MIDI driver supports an extended
   primitive for note-playing that includes the note duration and
   schedules both the note-on and the note-off messages in the
   driver. Otherwise, return 0. */

#define sqMIDICanSetClock           5
/* Read-only. Return 1 if this MIDI driver's clock can be set
   via an extended primitive, 0 if not. */

#define sqMIDICanUseSemaphore       6
/* Read-only. Return 1 if this MIDI driver can signal a semaphore
   when MIDI input arrives. Otherwise, return 0. */

#define sqMIDIEchoOn                7
/* Read-write. If this flag is set to a non-zero value, and if
   the driver supports echoing, then incoming MIDI events will
   be echoed immediately. If this driver does not support echoing,
   then queries of this parameter will always return 0 and
   attempts to change its value will do nothing. */

#define sqMIDIUseControllerCache    8
/* Read-write. If this flag is set to a non-zero value, and if
   the driver supports a controller cache, then the driver will
   maintain a cache of the latest value seen for each MIDI controller,
   and control update messages will be filtered out of the incoming
   MIDI stream. An extended MIDI primitive allows the client to
   poll the driver for the current value of each controller. If
   this driver does not support a controller cache, then queries
   of this parameter will always return 0 and attempts to change
   its value will do nothing. */

#define sqMIDIEventsAvailable       9
/* Read-only. Return the number of MIDI bytes available in the input queue. */

#define sqMIDIFlushDriver           10
/* Write-only. Setting this parameter to any value forces the driver
   to flush its I/O buffer, discarding all unprocessed data. Reading
   this parameter returns 0. */

#define sqMIDIClockTicksPerSec      11
/* Read-only. Return the MIDI clock rate in ticks per second. */

#define sqMIDIHasInputClock         12
/* Read-only. Return 1 if this MIDI driver timestamps incoming
   MIDI data with the current value of the MIDI clock, 0 otherwise.
   If the driver does not support such timestamping, then the
   client must read input data frequently and provide its own
   timestamping. */

/* Ring buffer for incoming CoreMIDI bytes */
#define MIDI_RING_SIZE 8192

typedef struct {
	char            name[256];
	MIDIEndpointRef source;      /* 0 if output-only */
	MIDIEndpointRef destination; /* 0 if input-only */
	int             direction;   /* 1 = input, 2 = output, 3 = bidirectional */
	bool            isOpen;
	int             readSemaIndex;
	uint8_t         ring[MIDI_RING_SIZE];
	uint32_t        head;
	uint32_t        tail;
	os_unfair_lock  lock;
} SqCoreMIDIPort;

#define MAX_COREMIDI_PORTS 64

static MIDIClientRef   gMidiClient  = 0;
static MIDIPortRef     gInputPort   = 0;
static MIDIPortRef     gOutputPort  = 0;
static SqCoreMIDIPort  gPorts[MAX_COREMIDI_PORTS];
static int             gPortCount   = 0;
/* Set by the CoreMIDI notify block, consumed on the VM thread */
static atomic_bool     gPortsStale  = false;
static OSStatus        gSendError   = noErr;

/* Built-in Apple DLS General MIDI Synthesizer (replaces QuickTime Music) */
static AUGraph         gSynthGraph  = NULL;
static AudioUnit       gSynthUnit   = NULL;
static bool            gSynthOpen   = false;

/* MIDI 1.0 Byte-Stream Parser State (used for both CoreMIDI out & DLSSynth) */
enum { idle, want1of2, want2of2, want1of1, sysExclusive };

/* SysEx chunk positions, numbered as in UMP SysEx7 */
enum { sxComplete = 0, sxStart = 1, sxContinue = 2, sxEnd = 3 };
#define SYSEX_CHUNK 6

typedef struct {
	int state;
	int argByte1;
	int argByte2;
	int lastCmdByte;
	uint8_t sx[SYSEX_CHUNK];   /* pending SysEx data, without F0/F7 */
	int sxLen;
	bool sxStarted;            /* a chunk has already been emitted */
} MidiParserState;

/* The DLS synth needs a whole message; longer ones are dropped */
#define SYNTH_SYSEX_MAX 65536
static uint8_t gSynthSysEx[SYNTH_SYSEX_MAX];
static size_t  gSynthSysExLen = 0;
static bool    gSynthSysExOverflow = false;

static MidiParserState gSynthParser;
static MidiParserState gPortParsers[MAX_COREMIDI_PORTS];

static const char argumentBytes[128] = {
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
	3, 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
};

/* Forward declarations */
static void refreshCoreMIDIPorts(void);
static void closeDLSSynth(void);
static bool openDLSSynth(void);

/*** Ring Buffer Helpers ***/

/* Push all of bytes or none of it, so that overflow never splits a message */
static void ringPushBytes(SqCoreMIDIPort *port, const uint8_t *bytes, size_t len) {
	if (!port || len == 0) return;

	int sema = 0;
	os_unfair_lock_lock(&port->lock);
	size_t used = (port->head + MIDI_RING_SIZE - port->tail) % MIDI_RING_SIZE;
	if (port->isOpen && len <= MIDI_RING_SIZE - 1 - used) {
		for (size_t i = 0; i < len; i++) {
			port->ring[port->head] = bytes[i];
			port->head = (port->head + 1) % MIDI_RING_SIZE;
		}
		sema = port->readSemaIndex;
	}
	os_unfair_lock_unlock(&port->lock);

	if (sema > 0) {
		interpreterProxy->signalSemaphoreWithIndex(sema);
	}
}

static uint32_t ringAvailable(SqCoreMIDIPort *port) {
	os_unfair_lock_lock(&port->lock);
	uint32_t avail = (port->head + MIDI_RING_SIZE - port->tail) % MIDI_RING_SIZE;
	os_unfair_lock_unlock(&port->lock);
	return avail;
}

static int ringPopBytes(SqCoreMIDIPort *port, uint8_t *dst, int maxLen) {
	int count = 0;
	os_unfair_lock_lock(&port->lock);
	while (count < maxLen && port->tail != port->head) {
		dst[count++] = port->ring[port->tail];
		port->tail = (port->tail + 1) % MIDI_RING_SIZE;
	}
	os_unfair_lock_unlock(&port->lock);
	return count;
}

static void ringFlush(SqCoreMIDIPort *port) {
	os_unfair_lock_lock(&port->lock);
	port->head = 0;
	port->tail = 0;
	os_unfair_lock_unlock(&port->lock);
}

/*** CoreMIDI Endpoint Enumeration & UMP Input Callback ***/

static void copyEndpointName(MIDIEndpointRef ep, char *buf, size_t bufSize) {
	CFStringRef str = NULL;
	buf[0] = '\0';
	if (MIDIObjectGetStringProperty(ep, kMIDIPropertyDisplayName, &str) != noErr || !str) {
		MIDIObjectGetStringProperty(ep, kMIDIPropertyName, &str);
	}
	if (str) {
		CFStringGetCString(str, buf, bufSize, kCFStringEncodingUTF8);
		CFRelease(str);
	}
	if (buf[0] == '\0') {
		snprintf(buf, bufSize, "CoreMIDI Endpoint %u", (unsigned int)ep);
	}
}

/* Size in 32-bit words of a Universal MIDI Packet, indexed by message type */
static const uint8_t umpWords[16] = { 1,1,1,2, 2,4,1,1, 2,2,2,3, 3,4,4,4 };

static void handleIncomingEventList(const MIDIEventList *evtlist, void *srcConnRefCon) {
	SqCoreMIDIPort *port = (SqCoreMIDIPort *)srcConnRefCon;
	if (!port) return;

	const MIDIEventPacket *packet = &evtlist->packet[0];
	for (UInt32 i = 0; i < evtlist->numPackets; i++) {
		UInt32 w = 0;
		while (w < packet->wordCount) {
			uint32_t word = packet->words[w];
			uint8_t msgType = (word >> 28) & 0x0F;
			UInt32 size = umpWords[msgType];
			if (w + size > packet->wordCount) break; /* truncated */

			if (msgType == 0x1 || msgType == 0x2) {
				/* System Common / Real Time (1), MIDI 1.0 Channel Voice (2) */
				uint8_t status = (word >> 16) & 0xFF;
				uint8_t bytes[3] = { status, (word >> 8) & 0xFF, word & 0xFF };
				int len = 1;

				if (status >= 0x80 && status < 0xF0) {
					len = 1 + argumentBytes[status - 0x80];
				} else if (status == 0xF1 || status == 0xF3) {
					len = 2;
				} else if (status == 0xF2) {
					len = 3;
				}
				ringPushBytes(port, bytes, (size_t)len);
			} else if (msgType == 0x3) {
				/* 64-bit Data Message (SysEx7) */
				uint32_t word2 = packet->words[w + 1];
				uint8_t status = (word >> 20) & 0x0F;
				uint8_t numBytes = (word >> 16) & 0x0F;
				uint8_t payload[SYSEX_CHUNK] = {
					(word >> 8) & 0xFF, word & 0xFF,
					(word2 >> 24) & 0xFF, (word2 >> 16) & 0xFF,
					(word2 >> 8) & 0xFF, word2 & 0xFF
				};
				uint8_t raw[SYSEX_CHUNK + 2];
				int outLen = 0;

				if (status == sxComplete || status == sxStart) raw[outLen++] = 0xF0;
				for (uint8_t b = 0; b < numBytes && b < SYSEX_CHUNK; b++) {
					raw[outLen++] = payload[b];
				}
				if (status == sxComplete || status == sxEnd) raw[outLen++] = 0xF7;
				ringPushBytes(port, raw, (size_t)outLen);
			}
			w += size;
		}
		packet = MIDIEventPacketNext(packet);
	}
}

/* Clear a table slot, leaving its lock alone: a late callback may hold it.
   Static storage is zero-filled, which is OS_UNFAIR_LOCK_INIT. */
static void resetPort(SqCoreMIDIPort *p) {
	os_unfair_lock_lock(&p->lock);
	p->name[0] = '\0';
	p->source = 0;
	p->destination = 0;
	p->direction = 0;
	p->isOpen = false;
	p->readSemaIndex = 0;
	p->head = p->tail = 0;
	os_unfair_lock_unlock(&p->lock);
}

/* VM thread only */
static void refreshCoreMIDIPorts(void) {
	/* Close any active connections before rebuilding table */
	for (int i = 0; i < gPortCount; i++) {
		if (gPorts[i].isOpen && gPorts[i].source != 0 && gInputPort != 0) {
			MIDIPortDisconnectSource(gInputPort, gPorts[i].source);
		}
		gPorts[i].isOpen = false;
	}
	gPortCount = 0;

	ItemCount numSources = MIDIGetNumberOfSources();
	ItemCount numDests   = MIDIGetNumberOfDestinations();
	bool destMatched[256] = { false };

	/* 1. Add all Sources, pairing with same-named Destinations as bidirectional */
	for (ItemCount s = 0; s < numSources && gPortCount < MAX_COREMIDI_PORTS; s++) {
		MIDIEndpointRef src = MIDIGetSource(s);
		if (src == 0) continue;

		SqCoreMIDIPort *p = &gPorts[gPortCount++];
		resetPort(p);
		copyEndpointName(src, p->name, sizeof(p->name));
		p->source = src;
		p->direction = 1; /* input */

		for (ItemCount d = 0; d < numDests && d < 256; d++) {
			if (destMatched[d]) continue;
			MIDIEndpointRef dst = MIDIGetDestination(d);
			char dstName[256];
			copyEndpointName(dst, dstName, sizeof(dstName));
			if (strcmp(p->name, dstName) == 0) {
				p->destination = dst;
				p->direction = 3; /* bidirectional */
				destMatched[d] = true;
				break;
			}
		}
	}

	/* 2. Add remaining unpaired Destinations as output-only ports */
	for (ItemCount d = 0; d < numDests && gPortCount < MAX_COREMIDI_PORTS; d++) {
		if (d < 256 && destMatched[d]) continue;
		MIDIEndpointRef dst = MIDIGetDestination(d);
		if (dst == 0) continue;

		SqCoreMIDIPort *p = &gPorts[gPortCount++];
		resetPort(p);
		copyEndpointName(dst, p->name, sizeof(p->name));
		p->destination = dst;
		p->direction = 2; /* output */
	}
}

/*** Apple DLS General MIDI Synthesizer (AudioToolbox) ***/

static void closeDLSSynth(void) {
	if (gSynthGraph) {
		AUGraphStop(gSynthGraph);
		AUGraphUninitialize(gSynthGraph);
		AUGraphClose(gSynthGraph);
		DisposeAUGraph(gSynthGraph);
		gSynthGraph = NULL;
		gSynthUnit = NULL;
	}
	gSynthOpen = false;
}

static bool openDLSSynth(void) {
	if (gSynthOpen) return true;

	AUNode synthNode, outNode;
	AudioComponentDescription cd = { 0 };

	if (NewAUGraph(&gSynthGraph) != noErr) return false;

	cd.componentType         = kAudioUnitType_MusicDevice;
	cd.componentSubType      = kAudioUnitSubType_DLSSynth;
	cd.componentManufacturer = kAudioUnitManufacturer_Apple;
	if (AUGraphAddNode(gSynthGraph, &cd, &synthNode) != noErr) {
		closeDLSSynth();
		return false;
	}

	cd.componentType         = kAudioUnitType_Output;
	cd.componentSubType      = kAudioUnitSubType_DefaultOutput;
	cd.componentManufacturer = kAudioUnitManufacturer_Apple;
	if (AUGraphAddNode(gSynthGraph, &cd, &outNode) != noErr ||
		AUGraphOpen(gSynthGraph) != noErr ||
		AUGraphConnectNodeInput(gSynthGraph, synthNode, 0, outNode, 0) != noErr ||
		AUGraphNodeInfo(gSynthGraph, synthNode, NULL, &gSynthUnit) != noErr ||
		AUGraphInitialize(gSynthGraph) != noErr ||
		AUGraphStart(gSynthGraph) != noErr) {
		closeDLSSynth();
		return false;
	}
	/* Set default GM instruments: drums on ch 10 (index 9), piano on others */
	for (int ch = 0; ch < 16; ch++) {
		if (ch == 9) {
			MusicDeviceMIDIEvent(gSynthUnit, 0xB0 | ch, 0, 120, 0); /* GM Percussion Bank */
			MusicDeviceMIDIEvent(gSynthUnit, 0xC0 | ch, 0, 0, 0);
		} else {
			MusicDeviceMIDIEvent(gSynthUnit, 0xB0 | ch, 0, 0, 0);   /* GM Melodic Bank */
			MusicDeviceMIDIEvent(gSynthUnit, 0xC0 | ch, 0, 0, 0);   /* Acoustic Grand Piano */
		}
	}
	memset(&gSynthParser, 0, sizeof(gSynthParser));
	gSynthParser.state = idle;
	gSynthOpen = true;
	return true;
}

/*** Outgoing MIDI Byte-Stream Parser (Running Status -> UMP or DLSSynth) ***/

typedef struct {
	void (*cmd)(void *ctx, uint8_t cmd, uint8_t arg1, uint8_t arg2);
	void (*sysex)(void *ctx, int position, const uint8_t *data, int len);
} MidiSink;

static void synthCmd(void *ctx, uint8_t cmd, uint8_t arg1, uint8_t arg2) {
	(void)ctx;
	if (!gSynthUnit) return;
	if ((cmd & 0xF0) == 0xC0 && (cmd & 0x0F) == 9) {
		/* Keep channel 10 in GM percussion bank when program changes arrive */
		MusicDeviceMIDIEvent(gSynthUnit, 0xB9, 0, 120, 0);
	}
	MusicDeviceMIDIEvent(gSynthUnit, cmd, arg1, arg2, 0);
}

static void synthSysEx(void *ctx, int position, const uint8_t *data, int len) {
	(void)ctx;
	if (position == sxComplete || position == sxStart) {
		gSynthSysEx[0] = 0xF0;
		gSynthSysExLen = 1;
		gSynthSysExOverflow = false;
	}
	if (gSynthSysExLen + (size_t)len + 1 > SYNTH_SYSEX_MAX) {
		gSynthSysExOverflow = true;
	} else {
		memcpy(gSynthSysEx + gSynthSysExLen, data, (size_t)len);
		gSynthSysExLen += (size_t)len;
	}
	if ((position == sxComplete || position == sxEnd) && !gSynthSysExOverflow && gSynthUnit) {
		gSynthSysEx[gSynthSysExLen++] = 0xF7;
		MusicDeviceSysEx(gSynthUnit, gSynthSysEx, (UInt32)gSynthSysExLen);
	}
}

static void sendUMP(MIDIEndpointRef dst, const uint32_t *words, int count) {
	if (!dst || !gOutputPort) return;
	MIDIEventList evtList;
	MIDIEventPacket *pkt = MIDIEventListInit(&evtList, kMIDIProtocol_1_0);
	MIDIEventListAdd(&evtList, sizeof(evtList), pkt, 0, (ByteCount)count, words);
	OSStatus err = MIDISendEventList(gOutputPort, dst, &evtList);
	if (err != noErr) gSendError = err;
}

static void coreMidiCmd(void *ctx, uint8_t cmd, uint8_t arg1, uint8_t arg2) {
	/* Message type 1 for system messages, 2 for channel voice */
	uint32_t mt = (cmd >= 0xF0) ? 0x1u : 0x2u;
	uint32_t word = (mt << 28) | ((uint32_t)cmd << 16)
				  | ((uint32_t)arg1 << 8) | (uint32_t)arg2;
	sendUMP((MIDIEndpointRef)(uintptr_t)ctx, &word, 1);
}

static void coreMidiSysEx(void *ctx, int position, const uint8_t *data, int len) {
	uint8_t d[SYSEX_CHUNK] = { 0 };
	memcpy(d, data, (size_t)len);
	uint32_t words[2];
	words[0] = (0x3u << 28) | ((uint32_t)position << 20) | ((uint32_t)len << 16)
			 | ((uint32_t)d[0] << 8) | (uint32_t)d[1];
	words[1] = ((uint32_t)d[2] << 24) | ((uint32_t)d[3] << 16)
			 | ((uint32_t)d[4] << 8) | (uint32_t)d[5];
	sendUMP((MIDIEndpointRef)(uintptr_t)ctx, words, 2);
}

static const MidiSink synthSink    = { synthCmd, synthSysEx };
static const MidiSink coreMidiSink = { coreMidiCmd, coreMidiSysEx };

static void parseAndSendByte(MidiParserState *ps, uint8_t aByte,
                             const MidiSink *sink, void *ctx) {
	if (aByte >= 0xF8) {
		/* Real-time: emit at once without disturbing running status or SysEx */
		if (aByte != 0xF9 && aByte != 0xFD) sink->cmd(ctx, aByte, 0, 0);
		return;
	}
	if (ps->state == sysExclusive) {
		if (aByte < 0x80) {
			if (ps->sxLen == SYSEX_CHUNK) {
				sink->sysex(ctx, ps->sxStarted ? sxContinue : sxStart, ps->sx, ps->sxLen);
				ps->sxStarted = true;
				ps->sxLen = 0;
			}
			ps->sx[ps->sxLen++] = aByte;
			return;
		}
		/* F7, or any other status byte, ends the message */
		sink->sysex(ctx, ps->sxStarted ? sxEnd : sxComplete, ps->sx, ps->sxLen);
		ps->state = idle;
		if (aByte == 0xF7) return;
	}
	if (aByte >= 0x80) {
		/* A status byte abandons any unfinished command */
		ps->state = idle;
		ps->lastCmdByte = 0;
		if (aByte == 0xF0) {
			ps->state = sysExclusive;
			ps->sxLen = 0;
			ps->sxStarted = false;
			return;
		}
		int argCount = argumentBytes[aByte - 0x80];
		if (argCount == 0) {
			/* F6 is Tune Request; F4, F5 and a stray F7 are ignored */
			if (aByte == 0xF6) sink->cmd(ctx, aByte, 0, 0);
			return;
		}
		ps->lastCmdByte = aByte;
		ps->state = (argCount == 1) ? want1of1 : want1of2;
		return;
	}
	/* Data byte */
	if (ps->state == idle) {
		if (ps->lastCmdByte == 0) return;
		/* Running status */
		ps->state = (argumentBytes[ps->lastCmdByte - 0x80] == 1) ? want1of1 : want1of2;
	}
	if (ps->state == want1of2) {
		ps->argByte1 = aByte;
		ps->state = want2of2;
		return;
	}
	if (ps->state == want2of2) {
		sink->cmd(ctx, (uint8_t)ps->lastCmdByte, (uint8_t)ps->argByte1, aByte);
	} else {
		sink->cmd(ctx, (uint8_t)ps->lastCmdByte, aByte, 0);
	}
	ps->state = idle;
	/* System Common messages do not establish running status */
	if (ps->lastCmdByte >= 0xF0) ps->lastCmdByte = 0;
}

/*** Squeak MIDIPlugin Public Entry Points ***/
int midiInit(void) {
	if (gMidiClient != 0) return true;

	/* The block may run on any thread, so it only raises a flag */
	OSStatus err = MIDIClientCreateWithBlock(CFSTR("Squeak"), &gMidiClient,
		^(const MIDINotification *message) {
			if (message->messageID == kMIDIMsgSetupChanged) {
				atomic_store(&gPortsStale, true);
			}
		});
	if (err != noErr) {
		gMidiClient = 0;
		return false;
	}
	err = MIDIInputPortCreateWithProtocol(gMidiClient, CFSTR("Squeak In"),
		kMIDIProtocol_1_0, &gInputPort,
		^(const MIDIEventList *evtlist, void *srcConnRefCon) {
			handleIncomingEventList(evtlist, srcConnRefCon);
		});
	if (err == noErr) {
		err = MIDIOutputPortCreate(gMidiClient, CFSTR("Squeak Out"), &gOutputPort);
	}
	if (err != noErr) {
		midiShutdown();
		return false;
	}
	atomic_store(&gPortsStale, false);
	refreshCoreMIDIPorts();
	return true;
}

int midiShutdown(void) {
	closeDLSSynth();
	for (int i = 0; i < gPortCount; i++) {
		if (gPorts[i].isOpen && gPorts[i].source != 0 && gInputPort != 0) {
			MIDIPortDisconnectSource(gInputPort, gPorts[i].source);
		}
		resetPort(&gPorts[i]);
	}
	if (gInputPort)  { MIDIPortDispose(gInputPort);    gInputPort = 0; }
	if (gOutputPort) { MIDIPortDispose(gOutputPort);   gOutputPort = 0; }
	if (gMidiClient) { MIDIClientDispose(gMidiClient); gMidiClient = 0; }
	gPortCount = 0;
	return 1;
}

/* Return the current value of the clock used to schedule MIDI events.
   The MIDI clock is assumed to wrap at or before half the maximum
   positive SmallInteger value. This allows events to be scheduled
   into the future without overflowing into LargePositiveIntegers.
   This implementation does not support event scheduling, so it
   just returns the value of the Squeak millisecond clock masked to 29 bits. */
int sqMIDIGetClock(void) {
	/* Same range as primitiveMIDIGetClock, so read timestamps compare */
	return interpreterProxy->ioMicroMSecs() & 0x1FFFFFFF;
}

/* Rebuild the table only while nothing is open, so that port numbers
   (including the synth's) never move under an open port */
static void refreshIfStale(void) {
	if (!atomic_load(&gPortsStale) || gSynthOpen) return;
	for (int i = 0; i < gPortCount; i++) {
		if (gPorts[i].isOpen) return;
	}
	atomic_store(&gPortsStale, false);
	refreshCoreMIDIPorts();
}

/* Return the number of available MIDI interfaces, including both
   hardware ports and software entities that act like ports. Ports
   are numbered from 0 to N-1, where N is the number returned by this
   primitive. */
int sqMIDIGetPortCount(void) {
	refreshIfStale();
	return gPortCount + 1; /* CoreMIDI ports (0..N-1) + Apple DLS Synth (N) */
}

/* Return an integer indicating the directionality of the given
   port where: 1 = input, 2 = output, 3 = bidirectional. Fail if
   there is no port of the given number. */
int sqMIDIGetPortDirectionality(int portNum) {
	if (portNum < 0 || portNum > gPortCount) {
		return interpreterProxy->success(false);
	}
	if (portNum == gPortCount) {
		return 2; /* Apple DLS Synth is output-only */
	}
	return gPorts[portNum].direction;
}

/* Copy the name of the given MIDI port into the string at the given
   address. Copy at most length characters, and return the number of
   characters copied. Fail if there is no port of the given number. */
int sqMIDIGetPortName(int portNum, char *namePtr, int length) {
	const char *srcName;
	if (portNum < 0 || portNum > gPortCount) {
		return interpreterProxy->success(false);
	}
	if (portNum == gPortCount) {
		srcName = "Apple DLS Synth";
	} else {
		srcName = gPorts[portNum].name;
	}
	int count = (int)strlen(srcName);
	if (count > length) count = length;
	memcpy(namePtr, srcName, (size_t)count);
	return count;
}

/* Open the given port, if possible. If non-zero, readSemaIndex
   specifies the index in the external objects array of a semaphore
   to be signalled when incoming MIDI data is available. The
   interfaceClockRate parameter is unused on CoreMIDI.
   Fail if there is no port of the given number. */
int sqMIDIOpenPort(int portNum, int readSemaIndex, int interfaceClockRate) {
#pragma unused(interfaceClockRate)
	if (portNum < 0 || portNum > gPortCount) {
		return interpreterProxy->success(false);
	}
	if (portNum == gPortCount) {
		if (!openDLSSynth()) {
			return interpreterProxy->success(false);
		}
		return 0;
	}
	SqCoreMIDIPort *p = &gPorts[portNum];
	if (p->isOpen) {
		sqMIDIClosePort(portNum);
	}
	memset(&gPortParsers[portNum], 0, sizeof(MidiParserState));
	os_unfair_lock_lock(&p->lock);
	p->head = p->tail = 0;
	p->readSemaIndex = readSemaIndex;
	p->isOpen = true;
	os_unfair_lock_unlock(&p->lock);

	if (p->source != 0 && gInputPort != 0) {
		if (MIDIPortConnectSource(gInputPort, p->source, p) != noErr) {
			os_unfair_lock_lock(&p->lock);
			p->isOpen = false;
			p->readSemaIndex = 0;
			os_unfair_lock_unlock(&p->lock);
			return interpreterProxy->success(false);
		}
	}
	return 0;
}

/* Close the given MIDI port. Do nothing if the port is not open.
   Fail if there is no port of the given number. */
int sqMIDIClosePort(int portNum) {
	if (portNum < 0 || portNum > gPortCount) {
		return interpreterProxy->success(false);
	}
	if (portNum == gPortCount) {
		closeDLSSynth();
		return 0;
	}
	SqCoreMIDIPort *p = &gPorts[portNum];
	if (p->isOpen) {
		if (p->source != 0 && gInputPort != 0) {
			MIDIPortDisconnectSource(gInputPort, p->source);
		}
		os_unfair_lock_lock(&p->lock);
		p->isOpen = false;
		p->readSemaIndex = 0;
		p->head = p->tail = 0;
		os_unfair_lock_unlock(&p->lock);
	}
	return 0;
}

/* Read or write the given MIDI driver parameter. If modify is 0,
   then newValue is ignored and the current value of the specified
   parameter is returned. If modify is non-zero, then the specified
   parameter is set to newValue. Note that many MIDI driver parameters
   are read-only; attempting to set one of these parameters fails.
   For boolean parameters, true = 1, false = 0. */
int sqMIDIParameter(int whichParameter, int modify, int newValue) {
#pragma unused(newValue)
	if (modify == 0) {
		switch (whichParameter) {
		case sqMIDIInstalled:          return (gMidiClient != 0) ? 1 : 0;
		case sqMIDIVersion:            return 200;
		case sqMIDICanUseSemaphore:    return 1;
		case sqMIDIEventsAvailable: {
			int total = 0;
			for (int i = 0; i < gPortCount; i++) {
				if (gPorts[i].isOpen) total += (int)ringAvailable(&gPorts[i]);
			}
			return total;
		}
		case sqMIDIClockTicksPerSec:   return 1000;
		case sqMIDIHasBuffer:
		case sqMIDIHasDurs:
		case sqMIDICanSetClock:
		case sqMIDIEchoOn:
		case sqMIDIUseControllerCache:
		case sqMIDIFlushDriver:
		case sqMIDIHasInputClock:
			return 0;
		default:
			return interpreterProxy->success(false);
		}
	} else {
		switch (whichParameter) {
		case sqMIDIEchoOn:
		case sqMIDIUseControllerCache:
			break;
		case sqMIDIFlushDriver:
			for (int i = 0; i < gPortCount; i++) {
				ringFlush(&gPorts[i]);
			}
			break;
		default:
			return interpreterProxy->success(false);
		}
	}
	return 0;
}

int sqMIDIParameterSet(int whichParameter, int newValue) {
	sqMIDIParameter(whichParameter, true, newValue);
	return 0;
}

int sqMIDIParameterGet(int whichParameter) {
	return sqMIDIParameter(whichParameter, false, 0);
}

/* bufferPtr is the address of the first byte of a Smalltalk
   ByteArray of the given length. Copy up to (count - 4) bytes
   of incoming MIDI data into that buffer, preceded by a 4-byte
   timestamp in the units of the MIDI clock, most significant byte
   first. Implementations that do not support timestamping of
   incoming data as it arrives (see sqMIDIHasInputClock) simply
   set the timestamp to the value of the MIDI clock when this
   function is called. Return the total number of bytes read,
   including the timestamp bytes. Return zero if no data is
   available. Fail if the buffer is shorter than five bytes,
   since there must be enough room for the timestamp plus at
   least one data byte. */
int sqMIDIPortReadInto(int portNum, int count, char *bufferPtr) {
	if (count < 5 || portNum < 0 || portNum >= gPortCount) {
		return interpreterProxy->success(false);
	}
	SqCoreMIDIPort *p = &gPorts[portNum];
	if (!p->isOpen) {
		return interpreterProxy->success(false);
	}
	int bytesRead = ringPopBytes(p, (uint8_t *)(bufferPtr + 4), count - 4);
	if (bytesRead == 0) return 0;
	int clock = sqMIDIGetClock();
	bufferPtr[0] = (char)((clock >> 24) & 0xFF);
	bufferPtr[1] = (char)((clock >> 16) & 0xFF);
	bufferPtr[2] = (char)((clock >> 8)  & 0xFF);
	bufferPtr[3] = (char)( clock        & 0xFF);
	return bytesRead + 4;
}

/* bufferPtr is the address of the first byte of a Smalltalk
   ByteArray of the given length. Send its contents to the given
   port when the MIDI clock reaches the given time. If time equals
   zero, then send the data immediately. Implementations that do
   not support a timestamped output queue, such as this one, always
   send the data immediately; see sqMIDIHasBuffer. */
int sqMIDIPortWriteFromAt(int portNum, int count, char *bufferPtr, int time) {
#pragma unused(time)
	if (portNum < 0 || portNum > gPortCount) {
		return interpreterProxy->success(false);
	}
	const uint8_t *bytes = (const uint8_t *)bufferPtr;
	if (portNum == gPortCount) {
		if (!gSynthOpen) return interpreterProxy->success(false);
		for (int i = 0; i < count; i++) {
			parseAndSendByte(&gSynthParser, bytes[i], &synthSink, NULL);
		}
		return count;
	}
	SqCoreMIDIPort *p = &gPorts[portNum];
	if (!p->isOpen || p->destination == 0) {
		return interpreterProxy->success(false);
	}
	gSendError = noErr;
	for (int i = 0; i < count; i++) {
		parseAndSendByte(&gPortParsers[portNum], bytes[i], &coreMidiSink,
						 (void *)(uintptr_t)p->destination);
	}
	if (gSendError != noErr) {
		return interpreterProxy->success(false);
	}
	return count;
}
