//
//  main.swift
//  notch — pure-logic tests
//
//  Entry point. Add new suites here; `scripts/run-swift-tests.sh` compiles the
//  sources under test together with this folder and runs the result.
//

import Foundation

let suites: [() -> Bool] = [
    SpotifyAdDetectorTests.run,
    SpotifyAdMutePolicyTests.run,
    ProjectScheduleReconcilerTests.run,
]

let allPassed = suites.reduce(true) { passedSoFar, suite in
    let passed = suite()
    return passedSoFar && passed
}

exit(allPassed ? 0 : 1)
