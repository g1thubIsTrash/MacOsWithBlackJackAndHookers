// Per-app measurement (procs.m): energy and memory; helper processes count toward their app.
// Objective-C only, use only on the main thread.
#pragma once
#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, TBProcSort) { TBProcSortEnergy, TBProcSortMemory };

@interface TBProc : NSObject
@property pid_t pid;          // responsible process (the app)
@property double watts;       // average since the last measurement
@property double memoryBytes; // total memory footprint of all associated processes
@property(copy) NSString *name;
@property(strong) NSImage *icon;
@end

void procs_sample(void);  // new measurement; energy = average since the previous measurement
void procs_reset(void);   // discard the baseline (when not measuring for a while)
double procs_total_watts(void); // all processes together, last measurement
double procs_total_memory(void); // footprint of all processes together, last measurement
BOOL procs_energy_ready(void); // are there two measurements yet (energy needs a delta)?
NSArray<TBProc *> *procs_top(TBProcSort sort, NSUInteger n); // result of the last measurement
void procs_quit(pid_t pid);                               // quit the app (gracefully; SIGTERM for processes without an app)
