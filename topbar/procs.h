// Messung je App (procs.m): Energie und Speicher, Helfer-Prozesse zählen zu ihrer App.
// Nur für Objective-C, nur auf dem Main-Thread benutzen.
#pragma once
#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, TBProcSort) { TBProcSortEnergy, TBProcSortMemory };

@interface TBProc : NSObject
@property pid_t pid;          // verantwortlicher Prozess (die App)
@property double watts;       // Durchschnitt seit der letzten Messung
@property double memoryBytes; // Summe des Speicher-Footprints aller zugehörigen Prozesse
@property(copy) NSString *name;
@property(strong) NSImage *icon;
@end

void procs_sample(void);  // neue Messung; Energie = Durchschnitt seit der vorigen Messung
void procs_reset(void);   // Basis verwerfen (wenn länger nicht gemessen wird)
BOOL procs_energy_ready(void); // gibt es schon zwei Messungen (Energie braucht eine Differenz)?
NSArray<TBProc *> *procs_top(TBProcSort sort, NSUInteger n); // Ergebnis der letzten Messung
void procs_quit(pid_t pid);                               // App beenden (sanft, per SIGTERM bei Prozessen ohne App)
