package mobilecore

import "runtime/debug"

// ReleaseMemory forces one garbage collection and returns freed Go heap pages
// to the operating system. The iOS provider calls it from a background queue
// on an OS memory warning, before the native protection's critical/reset
// thresholds. It blocks the caller for one collection and never closes
// connections or replaces the running core.
func ReleaseMemory() {
	debug.FreeOSMemory()
}
