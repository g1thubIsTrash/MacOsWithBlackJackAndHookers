// Per-app measurement (procs.m): energy and memory; helper processes count toward their app.
// Objective-C only. procs_sample/procs_reset run on the measurement thread only; a TBProcSample
// is immutable after it was returned and may then be handed to the main thread.
#pragma once
#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, TBProcSort) { TBProcSortEnergy, TBProcSortMemory };

@interface TBProc : NSObject
@property pid_t pid;          // responsible process (the app)
@property double watts;       // average since the last measurement
@property double memoryBytes; // total memory footprint of all associated processes
@property BOOL closed;        // no longer running, but used energy within the window (pid is not valid any more)
@property(copy) NSString *path; // executable, nil if unknown
@property(copy) NSString *name;
@property(strong) NSImage *icon;
@end

// The result of one measurement.
@interface TBProcSample : NSObject
@property(readonly) NSArray<TBProc *> *groups;
@property(readonly) BOOL energyReady;   // was there a previous measurement (energy needs a delta)?
@property(readonly) double span;        // s: the energy is the average over this time (≈ the window)
@property(readonly) double totalWatts;  // all processes together
@property(readonly) double totalMemory; // footprint of all readable processes together
- (NSArray<TBProc *> *)top:(TBProcSort)sort count:(NSUInteger)n; // main thread (names, icons)
@end

// New measurement; energy = average over the last `window` seconds (or since the oldest snapshot).
TBProcSample *procs_sample(double window);
double procs_history_step(double window); // seconds between snapshots for that window
void procs_record(double window); // keeps a snapshot every 10 s for the window (cheap; no-op in between)
void procs_reset(void);           // discard the history (power display hidden)
void procs_quit(pid_t pid);                               // quit the app (gracefully; SIGTERM for processes without an app)
