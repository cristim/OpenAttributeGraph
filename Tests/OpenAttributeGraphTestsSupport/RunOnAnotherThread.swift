//
//  RunOnAnotherThread.swift
//  OpenAttributeGraphTestsSupport

import Foundation

// The thread drops its reference before withoutActuallyEscaping checks that none is left.
func runOnAnotherThread(_ run: () -> Void) {
    withoutActuallyEscaping(run) { run in
        var body: (() -> Void)? = run
        let finished = DispatchSemaphore(value: 0)
        Thread {
            body?()
            body = nil
            finished.signal()
        }.start()
        finished.wait()
    }
}
